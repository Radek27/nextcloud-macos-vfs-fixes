//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import RealmSwift

///
/// Realm database abstraction and management.
///
public final class FilesDatabaseManager: Sendable {
    public enum ErrorCode: Int {
        case metadataNotFound = -1000
        case parentMetadataNotFound = -1001
    }

    public enum ErrorUserInfoKey: String {
        case missingParentServerUrlAndFileName = "MissingParentServerUrlAndFileName"
    }

    static let missingParentChildIdentifierKey = "MissingParentChildIdentifier"
    static let errorDomain = "FilesDatabaseManager"

    static func error(code: ErrorCode, userInfo: [String: String]) -> NSError {
        NSError(domain: errorDomain, code: code.rawValue, userInfo: userInfo)
    }

    static func parentMetadataNotFoundError(for metadata: SendableItemMetadata) -> NSError {
        error(
            code: .parentMetadataNotFound,
            userInfo: [
                ErrorUserInfoKey.missingParentServerUrlAndFileName.rawValue: metadata.serverUrl,
                missingParentChildIdentifierKey: metadata.ocId
            ]
        )
    }

    private static let schemaVersion = SchemaVersion.addedBundleBases
    let logger: FileProviderLogger
    let account: Account

    var itemMetadatas: Results<RealmItemMetadata> {
        ncDatabase().objects(RealmItemMetadata.self)
    }

    /// Downloads of this domain which the system has not yet reported as materialized, kept here because one process can host several domains and each has its own manager.
    let pendingMaterializations = PendingMaterializationRegistry()

    /// Change notifications of this domain that arrived while its working set was being scanned.
    let workingSetSignals = WorkingSetSignalTracker()

    /// The folders of this domain whose ETag shows that nothing below them changed since the last working-set scan.
    let workingSetScanMemory = WorkingSetScanMemory()

    /// The item requests of this domain that are running, which working-set scans leave room for.
    let itemJobActivity = ItemJobActivity()

    /// The folders of this domain which the system currently shows with "Remove Downloaded Items".
    let removableFolderSnapshots = RemovableFolderSnapshots()

    /// The moves being sent to the server, which a working-set scan must not take for deletions.
    let itemMoveActivity = ItemMoveActivity()

    /// Spares every access from opening the database file again.
    private let openDatabase: OpenDatabase?

    ///
    /// Convenience initializer which defines a default configuration for Realm.
    ///
    /// - Parameters:
    ///     - customConfiguration: Optional custom Realm configuration to use instead of the default one.
    ///     - account: The Nextcloud account for which the database is being created.
    ///     - customDatabaseDirectory: Optional custom directory where the database files should be stored. If not provided, the default directory will be used.
    ///
    public init(realmConfiguration customConfiguration: Realm.Configuration? = nil, account: Account, databaseDirectory customDatabaseDirectory: URL? = nil, fileProviderDomainIdentifier: NSFileProviderDomainIdentifier, log: any FileProviderLogging) {
        self.account = account
        logger = FileProviderLogger(category: "FilesDatabaseManager", log: log)

        let defaultDatabaseDirectory = FileManager.default.fileProviderDomainSupportDirectory(for: fileProviderDomainIdentifier)

        guard let databaseDirectory = customDatabaseDirectory ?? defaultDatabaseDirectory else {
            logger.fault("Neither custom nor default database directory defined!")
            openDatabase = nil
            return
        }

        let databaseLocation = databaseDirectory
            .appendingPathComponent(fileProviderDomainIdentifier.rawValue)
            .appendingPathExtension("realm")

        if customConfiguration == nil {
            workingSetScanMemory.persist(to: databaseDirectory.appendingPathComponent("\(fileProviderDomainIdentifier.rawValue)-working-set-scan.json"))
        }

        let configuration = customConfiguration ?? Realm.Configuration(
            fileURL: databaseLocation,
            schemaVersion: Self.schemaVersion.rawValue,
            migrationBlock: { migration, oldSchemaVersion in
                if oldSchemaVersion == SchemaVersion.initial.rawValue {
                    var localFileMetadataOcIds = Set<String>()

                    migration.enumerateObjects(ofType: "LocalFileMetadata") { oldObject, _ in
                        guard let oldObject, let lfmOcId = oldObject["ocId"] as? String else {
                            return
                        }

                        localFileMetadataOcIds.insert(lfmOcId)
                    }

                    migration.enumerateObjects(ofType: RealmItemMetadata.className()) { _, newObject in
                        guard let newObject,
                              let imOcId = newObject["ocId"] as? String,
                              localFileMetadataOcIds.contains(imOcId)
                        else { return }

                        newObject["downloaded"] = true
                        newObject["uploaded"] = true
                    }
                }

                if oldSchemaVersion < SchemaVersion.addedCanonicalPathKeysToRealmItemMetadata.rawValue {
                    migration.enumerateObjects(ofType: RealmItemMetadata.className()) { _, newObject in
                        guard let newObject,
                              let serverUrl = newObject["serverUrl"] as? String,
                              let fileName = newObject["fileName"] as? String
                        else { return }

                        newObject["normalizedServerUrl"] = serverUrl.precomposedStringWithCanonicalMapping
                        newObject["normalizedFileName"] = fileName.precomposedStringWithCanonicalMapping
                    }
                }
            },
            shouldCompactOnLaunch: Self.shouldCompact(totalBytes:usedBytes:),
            objectTypes: [
                RealmItemMetadata.self,
                RealmBundleBase.self,
                RealmExcludedFromSyncItem.self,
                RealmPackageModeApp.self,
                RealmPendingBundleCreate.self,
                RealmPlainFolderPackage.self,
                RealmServerBundle.self,
                RemoteFileChunk.self,
                RealmPendingChunkUploadCleanup.self,
                RealmChangeDeliverySession.self,
                RealmChangeDeliveryItem.self
            ]
        )

        Realm.Configuration.defaultConfiguration = configuration

        do {
            openDatabase = try OpenDatabase(configuration: configuration)
            logger.info("Successfully created Realm.")
        } catch {
            openDatabase = nil
            logger.fault("Error creating Realm: \(error)")
            return
        }

        repairPersistedLogicalAddresses()
    }

    ///
    /// Realm never gives free space back to the file system, and every write commit walks the whole file. After a big
    /// sync the file can be mostly empty space, which makes every single write slow (seen: a 337 MB file where one
    /// metadata write blocked ~16 other operations). Compact when the file is large and at least half of it is unused, or when 100 MB or more is unused (a large
    /// account, e.g. 220k items using 185 MB of a 337 MB file, stays above half used yet carries a lot of slack).
    /// Realm only calls this when the first instance in the process opens the file and no other process has it open.
    ///
    static let compactionMinimumFileSize = 50 * 1024 * 1024

    static let compactionMinimumFreeBytes = 100 * 1024 * 1024

    static func shouldCompact(totalBytes: Int, usedBytes: Int) -> Bool {
        guard totalBytes > compactionMinimumFileSize else { return false }
        return Double(usedBytes) / Double(totalBytes) < 0.5 || totalBytes - usedBytes >= compactionMinimumFreeBytes
    }

    func ncDatabase() -> Realm {
        let realm = try! Realm()
        realm.refresh()
        return realm
    }

    ///
    /// Concurrent queue for synchronous database calls made from an `async` context. Realm serialises writes itself,
    /// and every call opens a refreshed instance for its own thread.
    ///
    private static let blockingCallQueue = DispatchQueue(
        label: "com.nextcloud.desktopclient.fileprovider.database", qos: .userInitiated, attributes: .concurrent
    )

    ///
    /// Run `work` on a queue of its own, suspending the caller rather than blocking a thread of the cooperative pool
    /// while Realm waits for the write lock.
    ///
    /// `work` calls the synchronous methods of this type, each of which opens the database on its own.
    ///
    public func perform<T: Sendable>(
        _ work: @escaping @Sendable (FilesDatabaseManager) -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            Self.blockingCallQueue.async { continuation.resume(returning: work(self)) }
        }
    }

    public func anyItemMetadatasForAccount(_ account: String) -> Bool {
        !itemMetadatas.where { $0.account == account }.isEmpty
    }

    public func itemMetadata(ocId: String) -> SendableItemMetadata? {
        // Realm objects are live-fire, i.e. they will be changed and invalidated according to
        // changes in the db.
        //
        // Let's therefore create a copy
        if let itemMetadata = itemMetadatas.where({ $0.ocId == ocId }).first {
            return SendableItemMetadata(value: itemMetadata)
        }

        return nil
    }

    public func itemMetadata(_ identifier: NSFileProviderItemIdentifier) -> SendableItemMetadata? {
        itemMetadata(ocId: identifier.rawValue)
    }

    /// The item and its parent's identifier, read from one Realm snapshot: each `ncDatabase()` call
    /// refreshes the Realm, which waits on a lock shared by every thread. The parent is `nil` when it
    /// is not in the database. Items directly in the trash report the trash container, and items inside a
    /// trashed folder that folder: the system would otherwise move them out of it, right into the trash.
    func itemMetadataWithLocalParent(
        _ identifier: NSFileProviderItemIdentifier
    ) -> (metadata: SendableItemMetadata, parent: NSFileProviderItemIdentifier?)? {
        let metadatas = itemMetadatas
        guard let row = metadatas.where({ $0.ocId == identifier.rawValue }).first else {
            return nil
        }
        let metadata = SendableItemMetadata(value: row)
        let parent: NSFileProviderItemIdentifier? = parentItemIdentifierFromMetadata(metadata, in: metadatas)
            ?? (metadata.isTrashed ? .trashContainer : nil)
        return (metadata, parent)
    }

    /// Return whether metadata exists for any numeric WebDAV file ID received from notify-push.
    public func containsAnyItemMetadata(fileIds: Set<String>) -> Bool {
        guard !fileIds.isEmpty else {
            return false
        }

        // Queried by the database instead of loading every row: the client waits only briefly for the answer,
        // and when it times out the push bypasses the extension and can be lost.
        return !itemMetadatas.where { $0.fileId.in(fileIds) }.isEmpty
    }

    ///
    /// Return the `ocId` of each visited folder among the given numeric WebDAV file IDs received from notify-push.
    ///
    /// A notification carries the file IDs of the changed item and of all its ancestors, so these are the folders
    /// whose contents may have changed.
    ///
    public func visitedDirectoryOcIds(fileIds: Set<String>) -> Set<String> {
        guard !fileIds.isEmpty else {
            return []
        }

        let directories = itemMetadatas.where {
            $0.fileId.in(fileIds) && $0.directory && $0.visitedDirectory && !$0.deleted
        }

        return Set(directories.map(\.ocId))
    }

    ///
    /// Look up the item metadata by its account identifier and remote address.
    ///
    /// - Parameters:
    ///     - account: The account this item is scoped by.
    ///     - remoteURL: The full remote URL of the item as a `String`.
    ///
    /// - Returns: Metadata related to the item found by the parameters.
    ///
    public func itemMetadata(account: String, locatedAtRemoteUrl rawRemoteURL: String) -> SendableItemMetadata? {
        itemMetadata(account: account, locatedAtRemoteUrl: rawRemoteURL, in: itemMetadatas)
    }

    /// Variant reading from `metadatas`, so callers can make several lookups against one Realm snapshot.
    func itemMetadata(account: String, locatedAtRemoteUrl rawRemoteURL: String, in metadatas: Results<RealmItemMetadata>) -> SendableItemMetadata? {
        guard var urlComponents = URLComponents(string: rawRemoteURL) else {
            logger.error("Failed to create URL components from raw remote URL.", [.account: account, .url: rawRemoteURL])
            return nil
        }

        // Clear everything which is not part of the path to be able to derive a prefix which is then removed from the original raw remote URL.
        urlComponents.fragment = nil
        urlComponents.query = nil
        urlComponents.path = ""

        guard let baseURL = urlComponents.url else {
            logger.error("Failed to derive base URL from components.", [.account: account, .url: rawRemoteURL])
            return nil
        }

        guard let basePrefix = baseURL.absoluteString.removingPercentEncoding else {
            logger.error("Failed to derive absolute string from base URL.", [.account: account, .url: rawRemoteURL])
            return nil
        }

        let index = rawRemoteURL.index(rawRemoteURL.startIndex, offsetBy: basePrefix.count)
        let rawRemotePath = rawRemoteURL.suffix(from: index)
        let pathComponents = rawRemotePath.split(separator: "/")

        // Get the file name but also take the possible fragment into consideration which is not part of a URL path but a file name.
        // Hence a .lastPathComponent does not work and the path must be split by its slashes.
        guard let fileNameSubstring = pathComponents.last else {
            return nil
        }

        let fileName = String(fileNameSubstring)

        // Derive the parent address by removing the last path component and discarding the fragment which may actually be part of the file name and not a URL fragment.
        let parentPathComponents = pathComponents.dropLast()
        let parentPath = "/\(parentPathComponents.joined(separator: "/"))"
        let rawParentURL = baseURL.absoluteString + parentPath

        if let metadata = metadatas.where({ item in
            RealmItemMetadata.hasLocation(
                item,
                serverUrl: rawParentURL,
                fileName: fileName
            )
        }).first {
            return SendableItemMetadata(value: metadata)
        }

        return nil
    }

    ///
    /// Fetch the metadata object for the root container of the given account.
    ///
    /// This is useful for when you have only the `NSFileProviderItemIdentifier.rootContainer` but no `ocId` to look up metadata by.
    ///
    public func rootItemMetadata(account: Account) -> SendableItemMetadata? {
        guard let object = itemMetadatas.where({ $0.account == account.ncKitAccount && $0.directory && $0.path == Account.webDavFilesUrlSuffix }).first else {
            return nil
        }

        return SendableItemMetadata(value: object)
    }

    public func itemMetadatas(account: String) -> [SendableItemMetadata] {
        itemMetadatas
            .where { $0.account == account }
            .toUnmanagedResults()
    }

    public func itemMetadatas(
        account: String, underServerUrl serverUrl: String
    ) -> [SendableItemMetadata] {
        itemMetadatas
            .where { item in
                item.account == account &&
                    RealmItemMetadata.hasServerUrl(item, equalTo: serverUrl, includingDescendants: true)
            }
            .toUnmanagedResults()
    }

    ///
    /// Resolve the parent's "Always keep downloaded" flag for a metadata
    /// that is about to be persisted as a fresh row.
    ///
    /// Mirrors the inheritance applied to locally-created items in
    /// `Item+Create.swift` so a sibling appearing via remote enumeration
    /// acquires the same `contentPolicy` and Finder overlay without the user
    /// having to re-toggle the parent (#10054).
    ///
    /// Checking only the immediate parent is sufficient: the recursive
    /// enable in `Item.set(keepDownloaded:domain:)` sets the flag on every
    /// then-known descendant of the pinned ancestor, so every intermediate
    /// directory between the pin root and this new item is itself pinned.
    ///
    /// Falls back to the root container when no parent row exists at the
    /// item's `serverUrl` — items directly under the user's home are stored
    /// against a synthesised root keyed by ocId, not by serverUrl/fileName.
    ///
    func inheritedKeepDownloaded(for metadata: SendableItemMetadata) -> Bool {
        if let parent = parentDirectoryMetadataForItem(metadata) {
            return parent.keepDownloaded
        }

        if let root = itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue) {
            return root.keepDownloaded
        }

        return false
    }

    ///
    /// The children the database has for a folder.
    ///
    private func children(ofServerUrl serverUrl: String, account: String, in database: Realm) -> Results<RealmItemMetadata> {
        var cleanServerUrl = serverUrl
        if cleanServerUrl.last == "/" {
            cleanServerUrl.removeLast()
        }
        return database
            .objects(RealmItemMetadata.self)
            .where { item in
                // The root is handled as the read target.
                item.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue &&
                    RealmItemMetadata.hasServerUrl(item, equalTo: cleanServerUrl, includingDescendants: false) &&
                    item.account == account
            }
    }

    ///
    /// What the database had for a child of a folder before a listing of the folder was requested.
    ///
    public struct ChildBeforeListing: Sendable {
        let etag: String
        let uploaded: Bool
        let deleted: Bool
    }

    ///
    /// The children of a folder by `ocId`, to be taken before requesting a listing of the folder.
    ///
    /// The server may make the listing before an upload or move of ours is finished, and we may process it afterwards:
    /// - Only a child uploaded before the request can be missing from the listing because it was deleted.
    /// - A file that got another etag since the request may be listed with an outdated one.
    /// - Only a child marked deleted before the request is known to exist when it is listed.
    ///
    func childrenBeforeListing(ofServerUrl serverUrl: String, account: String) -> [String: ChildBeforeListing] {
        Dictionary(
            children(ofServerUrl: serverUrl, account: account, in: ncDatabase()).map {
                ($0.ocId, ChildBeforeListing(etag: $0.etag, uploaded: $0.uploaded, deleted: $0.deleted))
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    ///
    /// Whether a file was uploaded after the listing was requested and the listing has another version of it.
    ///
    /// Folders are left out: their etag also changes when another read of the same scan is stored, and keeping it could
    /// hide a change below them.
    ///
    private func isOutdated(_ listed: SendableItemMetadata, comparedTo existing: RealmItemMetadata, knownBeforeListing: [String: ChildBeforeListing]?) -> Bool {
        guard let knownBeforeListing, !existing.directory, !existing.deleted, existing.uploaded else {
            return false
        }
        return listed.etag != existing.etag && knownBeforeListing[existing.ocId]?.etag != existing.etag
    }

    private func processItemMetadatasToDelete(
        existingMetadatas: Results<RealmItemMetadata>,
        updatedMetadatas: [SendableItemMetadata],
        knownBeforeListing: [String: ChildBeforeListing]?
    ) -> [RealmItemMetadata] {
        // O(1) membership test instead of a per-existing linear scan of `updatedMetadatas`. The previous
        // `updatedMetadatas.contains(where:)` made this loop O(existing × updated) — with the linear scan
        // in `processItemMetadatasToUpdate` it was the dominant cost of a large non-paginated depth-1
        // write (measured ≈19 min, never completing, for a 6982-item flat folder; no index can fix an
        // in-memory scan). `existingMetadata` is already the managed row from the caller's `database`
        // handle and is value-copied before the write, so it is used directly — this also removes the
        // per-item `itemMetadatas` (`ncDatabase()`) re-open the old `.where{}.first` fetch incurred.
        let updatedOcIds = Set(updatedMetadatas.map(\.ocId))
        var deletedMetadatas: [RealmItemMetadata] = []

        for existingMetadata in existingMetadatas where !updatedOcIds.contains(existingMetadata.ocId) {
            if let knownBeforeListing, knownBeforeListing[existingMetadata.ocId]?.uploaded != true {
                logger.info("Keeping item missing from the listing because it arrived after the listing was requested.", [.item: existingMetadata.ocId])
                continue
            }

            deletedMetadatas.append(existingMetadata)

            logger.debug("Deleting item metadata during update.", [.item: existingMetadata.ocId])
        }

        return deletedMetadatas
    }

    private func processItemMetadatasToUpdate(existingMetadatas: Results<RealmItemMetadata>, updatedMetadatas: [SendableItemMetadata], keepExistingDownloadState: Bool, knownBeforeListing: [String: ChildBeforeListing]?) -> (newMetadatas: [SendableItemMetadata], updatedMetadatas: [SendableItemMetadata], directoriesNeedingRename: [SendableItemMetadata]) {
        var returningNewMetadatas: [SendableItemMetadata] = []
        var returningUpdatedMetadatas: [SendableItemMetadata] = []
        var directoriesNeedingRename: [SendableItemMetadata] = []

        // O(1) ocId lookup instead of `existingMetadatas.first(where:)` — the old per-item linear scan of
        // a Realm `Results` was O(updated × existing), the other half of the measured O(N²) large-folder
        // write. Keyed once up front (first occurrence wins, matching `.first(where:)`).
        var existingByOcId: [String: RealmItemMetadata] = [:]
        existingByOcId.reserveCapacity(existingMetadatas.count)
        for existingMetadata in existingMetadatas where existingByOcId[existingMetadata.ocId] == nil {
            existingByOcId[existingMetadata.ocId] = existingMetadata
        }

        // `inheritedKeepDownloaded` depends on the item only through (account, parent serverUrl); every
        // child of a folder shares one serverUrl, so cache per serverUrl to collapse N parent lookups
        // (each a DB query) to one per distinct parent.
        var inheritedKeepDownloadedByServerUrl: [String: Bool] = [:]

        for var updatedMetadata in updatedMetadatas {
            // `existingMetadatas` holds only uploaded rows, but an upload in progress marks its row as not uploaded.
            // Treating that item as new would overwrite its row with the server payload and drop local-only state
            // such as `lockToken`, which made our own lock block the document ("Locked", read-only). Look the row up
            // by ocId instead, so it is updated, or skipped while in transit.
            // Only a row at the same location: an item that moved on the server is still handled as new here.
            let existingRow = existingByOcId[updatedMetadata.ocId] ?? ncDatabase()
                .object(ofType: RealmItemMetadata.self, forPrimaryKey: updatedMetadata.ocId)
                .flatMap { !$0.deleted && $0.hasSameLocation(as: updatedMetadata) ? $0 : nil }

            if let existingMetadata = existingRow {
                if isOutdated(updatedMetadata, comparedTo: existingMetadata, knownBeforeListing: knownBeforeListing) {
                    logger.info("Ignoring the listed version of a file uploaded after the listing was requested.", [
                        .item: updatedMetadata.ocId,
                        .eTag: updatedMetadata.etag,
                        .name: updatedMetadata.fileName
                    ])
                    continue
                }

                if updatedMetadata.etag == existingMetadata.etag {
                    updatedMetadata.fileProviderContentVersion = existingMetadata.fileProviderContentVersion
                }

                if existingMetadata.deleted, let knownBeforeListing, knownBeforeListing[existingMetadata.ocId]?.deleted != true {
                    logger.info("Ignoring a listed item deleted after the listing was requested.", [.item: updatedMetadata.ocId, .name: updatedMetadata.fileName])
                    continue
                }

                // The server has the item, so a mark from before the listing is wrong, even if nothing else changed.
                if existingMetadata.status == Status.normal.rawValue,
                   existingMetadata.deleted || !existingMetadata.isInSameDatabaseStoreableRemoteState(updatedMetadata)
                {
                    let pathChanged = !updatedMetadata.hasSameLocation(as: existingMetadata)

                    if updatedMetadata.directory, pathChanged {
                        directoriesNeedingRename.append(updatedMetadata)
                    }

                    if keepExistingDownloadState {
                        updatedMetadata.downloaded = existingMetadata.downloaded
                    }

                    updatedMetadata.visitedDirectory = existingMetadata.visitedDirectory
                    updatedMetadata.keepDownloaded = existingMetadata.keepDownloaded
                    updatedMetadata.isExecutable = mergedExecutableBit(received: updatedMetadata, stored: existingMetadata.isExecutable)
                    updatedMetadata.lockToken = pathChanged ? nil : existingMetadata.lockToken

                    returningUpdatedMetadatas.append(updatedMetadata)

                    logger.debug("Updated existing item metadata.", [
                        .item: updatedMetadata.ocId,
                        .eTag: updatedMetadata.etag,
                        .name: updatedMetadata.fileName,
                        .syncTime: updatedMetadata.syncTime.description
                    ])
                } else {
                    logger.debug("Skipping item metadata update; same as existing, or still in transit.", [
                        .item: updatedMetadata.ocId,
                        .eTag: updatedMetadata.etag,
                        .name: updatedMetadata.fileName,
                        .syncTime: updatedMetadata.syncTime.description
                    ])
                }

            } else { // This is a new metadata
                // Inherit the parent's "Always keep downloaded" flag so a file surfacing here via remote enumeration acquires the same pin as its already-pinned siblings (#10054).
                if let cached = inheritedKeepDownloadedByServerUrl[updatedMetadata.serverUrl] {
                    updatedMetadata.keepDownloaded = cached
                } else {
                    let inherited = inheritedKeepDownloaded(for: updatedMetadata)
                    inheritedKeepDownloadedByServerUrl[updatedMetadata.serverUrl] = inherited
                    updatedMetadata.keepDownloaded = inherited
                }

                returningNewMetadatas.append(updatedMetadata)

                logger.debug("Created new item metadata during update.", [.item: updatedMetadata.ocId])
            }
        }

        return (returningNewMetadatas, returningUpdatedMetadatas, directoriesNeedingRename)
    }

    /// ONLY HANDLES UPDATES FOR IMMEDIATE CHILDREN
    /// (in case of directory renames/moves, the changes are recursed down)
    ///
    /// - Parameter knownBeforeListing: The ``childrenBeforeListing(ofServerUrl:account:)`` from before the listing was
    ///   requested. Files uploaded since are neither deleted nor set back to an older version. With `nil`, the listing
    ///   is taken as it is.
    public func depth1ReadUpdateItemMetadatas(
        account: String,
        serverUrl: String,
        updatedMetadatas: [SendableItemMetadata],
        keepExistingDownloadState: Bool,
        knownBeforeListing: [String: ChildBeforeListing]? = nil
    ) -> ChangeSet? {
        let database = ncDatabase()

        do {
            // Find the metadatas that we previously knew to be on the server for this account
            // (we need to check if they were uploaded to prevent deleting ignored/lock files)
            //
            // - the ones that do exist remotely still are either the same or have been updated
            // - the ones that don't have been deleted
            var cleanServerUrl = serverUrl
            if cleanServerUrl.last == "/" {
                cleanServerUrl.removeLast()
            }
            let existingMetadatas = children(ofServerUrl: cleanServerUrl, account: account, in: database).where { $0.uploaded }

            var updatedChildMetadatas = updatedMetadatas

            let readTargetMetadata: SendableItemMetadata? = if let targetMetadata = updatedMetadatas.first {
                // A read of a single file returns only that file. It is not a child of `serverUrl`, so handle it as
                // the read target only: as a child it was taken for a new item and recreated from the server
                // payload, which dropped local-only state such as `lockToken`.
                if targetMetadata.directory || targetMetadata.remotePath() == cleanServerUrl {
                    updatedChildMetadatas.removeFirst()
                } else {
                    targetMetadata
                }
            } else {
                nil
            }

            var metadatasToDelete = processItemMetadatasToDelete(
                existingMetadatas: existingMetadatas,
                updatedMetadatas: updatedChildMetadatas,
                knownBeforeListing: knownBeforeListing
            ).map {
                var metadata = SendableItemMetadata(value: $0)
                metadata.deleted = true
                return metadata
            }

            let metadatasToChange = processItemMetadatasToUpdate(
                existingMetadatas: existingMetadatas,
                updatedMetadatas: updatedChildMetadatas,
                keepExistingDownloadState: keepExistingDownloadState,
                knownBeforeListing: knownBeforeListing
            )

            var metadatasToUpdate = metadatasToChange.updatedMetadatas
            var metadatasToCreate = metadatasToChange.newMetadatas
            let directoriesNeedingRename = metadatasToChange.directoriesNeedingRename

            for metadata in directoriesNeedingRename {
                if let updatedDirectoryChildren = renameDirectoryAndPropagateToChildren(
                    ocId: metadata.ocId,
                    newServerUrl: metadata.serverUrl,
                    newFileName: metadata.fileName
                ) {
                    metadatasToUpdate += updatedDirectoryChildren
                }
            }

            var visitToRecord: String?

            if var readTargetMetadata {
                if readTargetMetadata.directory {
                    readTargetMetadata.visitedDirectory = true
                }

                if let existing = itemMetadata(ocId: readTargetMetadata.ocId) {
                    if readTargetMetadata.etag == existing.etag {
                        readTargetMetadata.fileProviderContentVersion = existing.fileProviderContentVersion
                    }

                    // `visitedDirectory` is local-only, so it takes no part in the remote-state
                    // comparison and is recorded separately from `metadatasToUpdate`, which is also
                    // the change set handed to the framework.
                    if readTargetMetadata.directory, !existing.visitedDirectory {
                        visitToRecord = readTargetMetadata.ocId
                    }

                    if existing.status == Status.normal.rawValue,
                       !existing.isInSameDatabaseStoreableRemoteState(readTargetMetadata)
                    {
                        logger.info("Depth 1 read target changed: \(readTargetMetadata.ocId)")
                        if keepExistingDownloadState {
                            readTargetMetadata.downloaded = existing.downloaded
                        }
                        readTargetMetadata.keepDownloaded = existing.keepDownloaded
                        // Local-only like in `processItemMetadatasToUpdate`: keep our lock token unless the item moved.
                        readTargetMetadata.lockToken = readTargetMetadata.hasSameLocation(as: existing) ? existing.lockToken : nil
                        metadatasToUpdate.insert(readTargetMetadata, at: 0)
                    }
                } else {
                    logger.info("Depth 1 read target is new: \(readTargetMetadata.ocId)")
                    // Inherit from the parent so a directory appearing here via remote enumeration (e.g. created on the server while the user already pinned its parent) picks up the same pin as siblings (#10054).
                    readTargetMetadata.keepDownloaded = inheritedKeepDownloaded(for: readTargetMetadata)
                    metadatasToCreate.insert(readTargetMetadata, at: 0)
                }
            }

            // An unchanged folder re-read has nothing to persist. Skip the write: every commit walks the whole file,
            // which is slow on a large database and blocks every other database call meanwhile.
            guard !metadatasToDelete.isEmpty || !metadatasToUpdate.isEmpty || !metadatasToCreate.isEmpty || visitToRecord != nil else {
                return ChangeSet(created: [], updated: [], deleted: [])
            }

            try database.write {
                // An item moved since the rows were read, for example to the trash, is not gone.
                metadatasToDelete.removeAll { metadata in
                    guard let row = database.objects(RealmItemMetadata.self).where({ $0.ocId == metadata.ocId }).first else {
                        return false
                    }
                    return !row.hasSameRemotePath(as: metadata.remotePath())
                }

                // Evict any logical-address duplicates before persisting fresh
                // payloads, so an ocId rotation (or rename whose target collides
                // with a third row) does not leave two non-deleted siblings at
                // the same `(account, serverUrl, fileName)`.
                for metadata in metadatasToCreate {
                    evictLogicalDuplicates(of: metadata, in: database)
                }
                for metadata in metadatasToUpdate {
                    evictLogicalDuplicates(of: metadata, in: database)
                }

                for metadata in metadatasToCreate where metadata.directory {
                    moveDescendants(ofMovedDirectory: metadata, in: database)
                }

                // Do not delete the metadatas that have been deleted
                database.add(metadatasToDelete.map { RealmItemMetadata(value: $0) }, update: .modified)
                database.add(metadatasToUpdate.map { RealmItemMetadata(value: $0) }, update: .modified)
                database.add(metadatasToCreate.map { RealmItemMetadata(value: $0) }, update: .all)

                if let visitToRecord,
                   let row = database.objects(RealmItemMetadata.self).where({ $0.ocId == visitToRecord }).first
                {
                    row.visitedDirectory = true
                }
            }

            return ChangeSet(
                created: metadatasToCreate, updated: metadatasToUpdate, deleted: metadatasToDelete
            )
        } catch {
            logger.error("Could not update any item metadatas.", [.error: error])
            return nil
        }
    }

    /// If setting a downloading or uploading status, also modified the relevant boolean properties
    /// of the item metadata object
    public func setStatusForItemMetadata(
        _ metadata: SendableItemMetadata, status: Status
    ) -> SendableItemMetadata? {
        guard let result = itemMetadatas.where({ $0.ocId == metadata.ocId }).first else {
            logger.debug("Did not update status for item metadata as it was not found. ocID: \(metadata.ocId)")
            return nil
        }

        do {
            let database = ncDatabase()
            let isUpdated = try database.write {
                // The row may have been deleted while this waited for the write lock.
                guard !result.isInvalidated else {
                    return false
                }

                result.status = status.rawValue
                if result.isDownload {
                    result.downloaded = false
                } else if result.isUpload {
                    result.uploaded = false
                }

                logger.debug("Updated status for item metadata.", [
                    .item: metadata.ocId,
                    .eTag: metadata.etag,
                    .name: metadata.fileName,
                    .syncTime: metadata.syncTime
                ])
                return true
            }
            return isUpdated ? SendableItemMetadata(value: result) : nil
        } catch {
            logger.error("Could not update status for item metadata.", [
                .item: metadata.ocId,
                .eTag: metadata.etag,
                .error: error,
                .name: metadata.fileName
            ])
        }

        return nil
    }

    public func addItemMetadata(_ metadata: SendableItemMetadata) {
        guard !metadata.ocId.isEmpty else {
            logger.error("Could not add metadata with an empty item identifier.", [.url: metadata.serverUrl])
            return
        }

        let database = ncDatabase()

        do {
            try database.write {
                evictLogicalDuplicates(of: metadata, in: database)
                database.add(RealmItemMetadata(value: metadata), update: .all)
                logger.debug("Added item metadata.", [.item: metadata.ocId, .name: metadata.fileName, .url: metadata.serverUrl])
            }
        } catch {
            logger.error("Failed to add item metadata.", [.item: metadata.ocId, .name: metadata.fileName, .url: metadata.serverUrl, .error: error])
        }
    }

    /// Add or update several metadata rows in one write transaction, like ``addItemMetadata(_:)`` does for one.
    /// Every commit walks the whole database file, so one write per item of a large folder is very slow.
    public func addItemMetadatas(_ metadatas: [SendableItemMetadata]) {
        let valid = metadatas.filter { !$0.ocId.isEmpty }
        guard !valid.isEmpty else { return }

        let database = ncDatabase()

        do {
            try database.write {
                for metadata in valid {
                    evictLogicalDuplicates(of: metadata, in: database)
                    database.add(RealmItemMetadata(value: metadata), update: .all)
                }
            }
            logger.debug("Added \(valid.count) item metadatas.")
        } catch {
            logger.error("Failed to add item metadatas.", [.error: error])
        }
    }

    /// Set the given `downloaded` and `visitedDirectory` values of several rows in one write transaction, leaving every other column and every missing row untouched; a failure discards the whole batch.
    func setMaterializationStates(_ states: [(ocId: String, downloaded: Bool?, visitedDirectory: Bool?)]) {
        guard !states.isEmpty else { return }

        let database = ncDatabase()

        do {
            try database.write {
                for state in states {
                    guard let item = database.object(ofType: RealmItemMetadata.self, forPrimaryKey: state.ocId) else { continue }

                    if let downloaded = state.downloaded {
                        item.downloaded = downloaded
                    }

                    if let visitedDirectory = state.visitedDirectory {
                        item.visitedDirectory = visitedDirectory
                    }
                }
            }
        } catch {
            logger.error("Failed to update the materialization state of item metadata records.", [.error: error])
        }
    }

    /**
     * @brief Records that the provider returned `.excludedFromSync` for an item.
     *
     * The marker is stored separately from item metadata so remote enumeration and
     * materialization updates cannot overwrite it before the system calls `deleteItem`.
     *
     * @param ocId The file provider item identifier to mark.
     * @return `true` when the marker was stored successfully.
     */
    @discardableResult
    func markItemAsExcludedFromSync(ocId: String) -> Bool {
        let database = ncDatabase()

        do {
            try database.write {
                database.add(RealmExcludedFromSyncItem(ocId: ocId), update: .all)
            }
            return true
        } catch {
            logger.error("Could not mark item as excluded from sync.", [.item: ocId, .error: error])
            return false
        }
    }

    ///
    /// Note that the system holds the app with this identifier as a package, see ``RealmPackageModeApp``.
    ///
    func markAppAsPackage(ocId: String) {
        let database = ncDatabase()

        guard database.object(ofType: RealmPackageModeApp.self, forPrimaryKey: ocId) == nil else {
            return
        }

        do {
            try database.write {
                database.add(RealmPackageModeApp(ocId: ocId), update: .all)
            }
        } catch {
            logger.error("Could not record that an app is held as a package.", [.item: ocId, .error: error])
        }
    }

    ///
    /// Whether the system holds the app with this identifier as a package, see ``RealmPackageModeApp``.
    ///
    func isAppHeldAsPackage(ocId: String) -> Bool {
        ncDatabase().object(ofType: RealmPackageModeApp.self, forPrimaryKey: ocId) != nil
    }

    ///
    /// Include these items in the next report of changes to the system, although nothing changed on the server.
    ///
    /// - Returns: Whether there is anything to report.
    ///
    func markForReporting(ocIds: [String]) -> Bool {
        let database = ncDatabase()
        let isKnown = { (ocId: String) in
            database.object(ofType: RealmItemMetadata.self, forPrimaryKey: ocId).map { !$0.deleted } ?? false
        }
        guard ocIds.contains(where: isKnown) else {
            return false
        }

        do {
            try database.write {
                for ocId in ocIds where isKnown(ocId) {
                    database.object(ofType: RealmItemMetadata.self, forPrimaryKey: ocId)?.syncTime = Date()
                }
            }
            return true
        } catch {
            logger.error("Could not mark items to be reported again.", [.error: error])
            return false
        }
    }

    ///
    /// Note that the system holds the package with this identifier as a plain folder, see ``RealmPlainFolderPackage``.
    ///
    func markPackageAsPlainFolder(ocId: String) {
        guard !isPackageHeldAsPlainFolder(ocId: ocId) else {
            return
        }
        let database = ncDatabase()

        do {
            try database.write {
                database.add(RealmPlainFolderPackage(ocId: ocId), update: .all)
            }
        } catch {
            logger.error("Could not record that a package is held as a plain folder.", [.item: ocId, .error: error])
        }
    }

    ///
    /// Whether the system holds the package with this identifier as a plain folder, see ``RealmPlainFolderPackage``.
    ///
    func isPackageHeldAsPlainFolder(ocId: String) -> Bool {
        ncDatabase().object(ofType: RealmPlainFolderPackage.self, forPrimaryKey: ocId) != nil
    }

    ///
    /// Whether the folder with this identifier is presented as a package because of its ``BundleMark``, see
    /// ``RealmServerBundle``.
    func isServerBundle(ocId: String) -> Bool {
        ncDatabase().object(ofType: RealmServerBundle.self, forPrimaryKey: ocId) != nil
    }

    ///
    /// Note which marked server folders are presented as packages, as a listing reported them.
    ///
    /// Only a folder this device has not listed before is presented by its mark. The system holds a folder it already
    /// knows with its first type, and refuses every update that would turn it into a package, so a mark set later, or
    /// lifted later, changes nothing here.
    ///
    func recordServerBundles(markedOcIds: some Sequence<String>) {
        let database = ncDatabase()
        let new = markedOcIds.filter {
            database.object(ofType: RealmServerBundle.self, forPrimaryKey: $0) == nil &&
                database.object(ofType: RealmItemMetadata.self, forPrimaryKey: $0) == nil
        }
        guard !new.isEmpty else {
            return
        }
        write(serverBundles: new)
    }

    ///
    /// Note that the system holds the bundle with this identifier as a package, as it sent it whole, see ``RealmServerBundle``.
    ///
    func recordServerBundleHeldAsPackage(ocId: String) {
        guard ncDatabase().object(ofType: RealmServerBundle.self, forPrimaryKey: ocId) == nil else {
            return
        }
        write(serverBundles: [ocId])
    }

    private func write(serverBundles ocIds: [String]) {
        let database = ncDatabase()

        do {
            try database.write {
                for ocId in ocIds {
                    database.add(RealmServerBundle(ocId: ocId), update: .all)
                }
            }
        } catch {
            logger.error("Could not record which folders are bundles.", [.error: error])
        }
    }

    ///
    /// Note that this device creates a bundle at `remotePath`, see ``RealmPendingBundleCreate``.
    ///
    func recordBundleCreate(itemIdentifier: String, remotePath: String) {
        let database = ncDatabase()

        do {
            try database.write {
                database.add(RealmPendingBundleCreate(itemIdentifier: itemIdentifier, remotePath: remotePath.precomposedStringWithCanonicalMapping), update: .all)
            }
        } catch {
            logger.error("Could not record a bundle being created.", [.item: itemIdentifier, .error: error])
        }
    }

    ///
    /// Whether this device creates, or created, the bundle with this identifier at `remotePath`, see ``RealmPendingBundleCreate``.
    ///
    func isOwnBundleCreate(itemIdentifier: String, remotePath: String) -> Bool {
        ncDatabase().object(ofType: RealmPendingBundleCreate.self, forPrimaryKey: itemIdentifier)?.remotePath == remotePath.precomposedStringWithCanonicalMapping
    }

    ///
    /// The fingerprints of the server manifests that a change of the bundle based on `contentVersion` already knows,
    /// see ``RealmBundleBase``.
    ///
    func knownBundleManifests(ocId: String, contentVersion: String) -> Set<String> {
        guard let base = ncDatabase().object(ofType: RealmBundleBase.self, forPrimaryKey: ocId) else {
            return []
        }
        let downloaded = base.downloadedVersion == contentVersion ? base.downloaded : nil
        return Set([base.uploaded, base.pending, downloaded].compactMap(\.self))
    }

    /// Note that the upload of a bundle's manifest starts, see ``RealmBundleBase``.
    func recordBundleManifestUploadStarted(ocId: String, fingerprint: String) {
        updateBundleBase(ocId: ocId) { $0.pending = fingerprint }
    }

    /// Note that the server holds a manifest this Mac uploaded, see ``RealmBundleBase``.
    func recordBundleManifestUploaded(ocId: String, fingerprint: String) {
        updateBundleBase(ocId: ocId) {
            $0.uploaded = fingerprint
            $0.pending = nil
        }
    }

    /// Note which manifest came with the downloaded version of a bundle, see ``RealmBundleBase``.
    func recordBundleManifestDownloaded(ocId: String, fingerprint: String?, contentVersion: String) {
        updateBundleBase(ocId: ocId) {
            $0.downloaded = fingerprint
            $0.downloadedVersion = contentVersion
        }
    }

    /// Keep what was recorded while a bundle was created under the identifier the server gave it, or drop it.
    func moveBundleBase(from identifier: String, to ocId: String?) {
        let database = ncDatabase()
        guard identifier != ocId, let base = database.object(ofType: RealmBundleBase.self, forPrimaryKey: identifier) else {
            return
        }

        do {
            try database.write {
                if let ocId {
                    let moved = RealmBundleBase(ocId: ocId)
                    moved.uploaded = base.uploaded
                    database.add(moved, update: .all)
                }
                database.delete(base)
            }
        } catch {
            logger.error("Could not move the record of a bundle's version.", [.item: identifier, .error: error])
        }
    }

    private func updateBundleBase(ocId: String, _ change: (RealmBundleBase) -> Void) {
        let database = ncDatabase()

        do {
            try database.write {
                let base = database.object(ofType: RealmBundleBase.self, forPrimaryKey: ocId) ?? database.create(RealmBundleBase.self, value: ["ocId": ocId])
                change(base)
            }
        } catch {
            logger.error("Could not record a bundle's version.", [.item: ocId, .error: error])
        }
    }

    /**
     * @brief Returns whether an item is awaiting the deletion callback caused by `.excludedFromSync`.
     * @param ocId The file provider item identifier to look up.
     */
    func isItemExcludedFromSync(ocId: String) -> Bool {
        ncDatabase().object(ofType: RealmExcludedFromSyncItem.self, forPrimaryKey: ocId) != nil
    }

    /**
     * @brief Removes the durable exclusion marker after local metadata deletion succeeds.
     * @param ocId The file provider item identifier whose marker should be removed.
     * @return `true` when the marker was removed successfully or was already absent.
     */
    @discardableResult
    func removeExcludedFromSyncMarker(ocId: String) -> Bool {
        let database = ncDatabase()

        guard let marker = database.object(ofType: RealmExcludedFromSyncItem.self, forPrimaryKey: ocId) else {
            return true
        }

        do {
            try database.write {
                database.delete(marker)
            }
            return true
        } catch {
            logger.error("Could not remove excluded-from-sync marker.", [.item: ocId, .error: error])
            return false
        }
    }

    ///
    /// The executable bit to store for an item just read from the server.
    ///
    /// The server does not know the bit, so `received` lacks it and the stored one is kept. Inside an app synced in
    /// folder mode the app's manifest already set it on `received` and decides alone, also that a file is not executable.
    ///
    func mergedExecutableBit(received: SendableItemMetadata, stored: Bool) -> Bool {
        guard stored, !received.isExecutable, !received.directory else {
            return received.isExecutable
        }
        return BundleSync.folderModeAppRoot(of: received.remotePath(), account: account, dbManager: self) == nil
    }

    ///
    /// Add or replace `metadata` while carrying over local-only fields the
    /// server payload cannot know about: ``keepDownloaded``, ``downloaded``,
    /// ``visitedDirectory``, ``lockToken``, ``isExecutable``, and the content version File Provider has already seen.
    ///
    /// Mirrors the preservation set applied by
    /// ``processItemMetadatasToUpdate`` for non-paginated reads. Use this from
    /// any code path that ingests fresh PROPFIND results (e.g. paginated
    /// enumeration); plain ``addItemMetadata(_:)`` would otherwise overwrite
    /// these fields back to their defaults via Realm's `update: .all`,
    /// silently undoing user-visible state such as "Always keep downloaded"
    /// (#9923).
    ///
    /// Returns the merged metadata that was persisted. Callers that report
    /// items back to the file-provider framework MUST forward the returned
    /// value rather than the input — otherwise the framework receives the
    /// pre-merge defaults and renders the item as if the local-only state
    /// (e.g. pinned-via-keep-downloaded) had been cleared.
    ///
    /// - Parameters:
    ///   - metadata: The freshly-built metadata to persist.
    ///   - preserveVisitedDirectory: When `false`, do not carry over
    ///     ``visitedDirectory`` from the existing row. Callers that have just
    ///     visited the directory in the current request should pass `false`
    ///     and pre-set `metadata.visitedDirectory = true`, so the visit is
    ///     recorded rather than overwritten by a stale `false` from the DB.
    ///
    @discardableResult
    public func addItemMetadataPreservingLocalState(_ metadata: SendableItemMetadata, preserveVisitedDirectory: Bool = true) -> SendableItemMetadata {
        var toWrite = metadata

        let metadatas = ncDatabase().objects(RealmItemMetadata.self)

        if let existing = metadatas.where({ $0.ocId == metadata.ocId }).first {
            toWrite.downloaded = existing.downloaded
            toWrite.keepDownloaded = existing.keepDownloaded
            toWrite.isExecutable = mergedExecutableBit(received: metadata, stored: existing.isExecutable)

            if preserveVisitedDirectory {
                toWrite.visitedDirectory = existing.visitedDirectory
            }

            toWrite.lockToken = existing.lockToken
            if toWrite.etag == existing.etag {
                toWrite.fileProviderContentVersion = existing.fileProviderContentVersion
            }

            // Skip a `normal` row whose remote state is unchanged, and also compare location and `deleted` because this row was found by `ocId` alone, and `visitedDirectory` because it is local-only. Rows that are not `normal` are always written, which resets them.
            if !existing.deleted,
               existing.status == Status.normal.rawValue,
               existing.hasSameLocation(as: toWrite),
               existing.isInSameDatabaseStoreableRemoteState(toWrite),
               existing.visitedDirectory == toWrite.visitedDirectory
            {
                logger.debug("Skipping item metadata write; database already holds this remote state.", [.item: toWrite.ocId, .name: toWrite.fileName])
                return toWrite
            }
        } else {
            // The ocId lookup missed. Before falling back to defaults from the
            // server payload, look for a single non-deleted, non-local-lock row
            // at the same logical address — an ocId rotation (restore-from-
            // trash, recreate during reconnect, upload finalizer assigning a
            // new server-side ocId) leaves the local-only state on the previous
            // row, and #9923's preservation contract would otherwise silently
            // drop `keepDownloaded`, `downloaded`, `visitedDirectory`, and
            // `lockToken`. Only carry over when exactly one candidate exists:
            // multiple candidates mean the DB is already in the duplicated
            // state and choosing one would risk merging from the row about to
            // be evicted. Eviction in `addItemMetadata` will then prune the
            // prior row in the same write that persists the fresh one.
            let logicalCandidates = metadatas.where { item in
                RealmItemMetadata.hasLocation(
                    item,
                    serverUrl: metadata.serverUrl,
                    fileName: metadata.fileName
                )
                    && !item.deleted
                    && !item.isLockFileOfLocalOrigin
            }

            if logicalCandidates.count == 1, let existing = logicalCandidates.first {
                toWrite.downloaded = existing.downloaded
                toWrite.keepDownloaded = existing.keepDownloaded
                toWrite.isExecutable = mergedExecutableBit(received: metadata, stored: existing.isExecutable)

                if preserveVisitedDirectory {
                    toWrite.visitedDirectory = existing.visitedDirectory
                }

                toWrite.lockToken = existing.lockToken
                if toWrite.etag == existing.etag {
                    toWrite.fileProviderContentVersion = existing.fileProviderContentVersion
                }
            } else {
                // No prior row at this ocId or logical address: this is a
                // genuinely new item. Inherit the parent's "Always keep
                // downloaded" flag so a file surfacing here via remote
                // enumeration acquires the same pin as its already-pinned
                // siblings (#10054).
                toWrite.keepDownloaded = inheritedKeepDownloaded(for: metadata)
            }
        }

        addItemMetadata(toWrite)
        return toWrite
    }

    ///
    /// Mark an item as deleted.
    ///
    /// This is a soft delete and does not actually delete data for which there is ``removeItemMetadata(ocId:)``.
    ///
    /// - Parameters:
    ///     - ocId: The unique identifier of the item.
    ///
    @discardableResult public func deleteItemMetadata(ocId: String) -> Bool {
        do {
            let results = itemMetadatas.where { $0.ocId == ocId }
            let database = ncDatabase()

            try database.write {
                results.forEach { $0.deleted = true }
                logger.debug("Marked item as deleted.", [.item: ocId])
            }

            return true
        } catch {
            logger.error("Could not mark item as deleted.", [.item: ocId, .error: error])
            return false
        }
    }

    ///
    /// Hard delete an item.
    ///
    /// Unlike ``deleteItemMetadata(ocId:)``, this actually deletes a data record.
    ///
    /// - Parameters:
    ///     - ocId: The unique identifier of the item.
    ///
    public func removeItemMetadata(ocId: String) {
        do {
            let database = ncDatabase()
            let results = itemMetadatas.where { $0.ocId == ocId }

            try database.write {
                database.delete(results)
                logger.debug("Removed item metadata from database.", [.item: ocId])
            }
        } catch {
            logger.error("Could not remove item metadata.", [.item: ocId, .error: error])
        }
    }

    public func renameItemMetadata(ocId: String, newServerUrl: String, newFileName: String) {
        guard let itemMetadata = itemMetadatas.where({ $0.ocId == ocId }).first else {
            logger.error("Could not find an item with ocID \(ocId) to rename to \(newFileName)")
            return
        }

        do {
            let database = ncDatabase()
            try database.write {
                // The row may have been deleted while this waited for the write lock.
                guard !itemMetadata.isInvalidated else {
                    logger.error("Item was deleted before it could be renamed.", [.item: ocId, .name: newFileName])
                    return
                }

                let oldFileName = itemMetadata.fileName
                let oldServerUrl = itemMetadata.serverUrl

                itemMetadata.updateLocation(serverUrl: newServerUrl, fileName: newFileName)
                itemMetadata.fileNameView = newFileName
                itemMetadata.lockToken = nil

                database.add(itemMetadata, update: .all)

                logger.debug("Renamed item \(oldFileName) to \(newFileName), moved from serverUrl: \(oldServerUrl) to serverUrl: \(newServerUrl)")
            }
        } catch {
            logger.error("Could not rename filename of item metadata with ocID: \(ocId) to proposed name \(newFileName) at proposed serverUrl \(newServerUrl).", [.error: error])
        }
    }

    func reconcileCompletedMove(
        ocId: String,
        sourcePath: String,
        newServerUrl: String,
        newFileName: String,
        isCancelled: () -> Bool
    ) throws -> SendableItemMetadata {
        let database = ncDatabase()
        let destinationPath = newServerUrl + "/" + newFileName
        return try database.write {
            guard !isCancelled() else { throw CancellationError() }
            guard let item = database.object(ofType: RealmItemMetadata.self, forPrimaryKey: ocId), !item.deleted else {
                throw NSFileProviderError(.cannotSynchronize)
            }
            if item.hasSameRemotePath(as: destinationPath) {
                return SendableItemMetadata(value: item)
            }
            guard item.hasSameRemotePath(as: sourcePath) else {
                throw NSFileProviderError(.cannotSynchronize)
            }

            let accountItems = database.objects(RealmItemMetadata.self).where { $0.account == item.account }
            let destinationItems = accountItems.where {
                RealmItemMetadata.hasLocation($0, serverUrl: newServerUrl, fileName: newFileName)
            }
            let destinationDescendants = accountItems.where {
                RealmItemMetadata.hasServerUrl($0, equalTo: destinationPath, includingDescendants: true)
            }
            // Realm cannot distinguish the descendants of folders that share a cached path.
            guard destinationItems.isEmpty, destinationDescendants.isEmpty else {
                logger.info("Move recovery found cached metadata at the destination.", [.item: ocId, .url: destinationPath])
                throw NSFileProviderError(.cannotSynchronize)
            }
            if item.directory {
                let otherSourceDirectories = accountItems.where { otherItem in
                    otherItem.directory
                        && otherItem.ocId != ocId
                        && RealmItemMetadata.hasLocation(otherItem, serverUrl: item.serverUrl, fileName: item.fileName)
                }
                guard otherSourceDirectories.isEmpty else {
                    logger.info("Move recovery found another cached directory at the source.", [.item: ocId, .url: sourcePath])
                    throw NSFileProviderError(.cannotSynchronize)
                }
                renameDirectoryDescendants(from: item.remotePath(), to: destinationPath, account: item.account, in: database)
            }

            item.updateLocation(serverUrl: newServerUrl, fileName: newFileName)
            item.fileNameView = newFileName
            item.lockToken = nil
            guard !isCancelled() else { throw CancellationError() }
            return SendableItemMetadata(value: item)
        }
    }

    public func parentItemIdentifierFromMetadata(
        _ metadata: SendableItemMetadata
    ) -> NSFileProviderItemIdentifier? {
        parentItemIdentifierFromMetadata(metadata, in: itemMetadatas)
    }

    func parentItemIdentifierFromMetadata(
        _ metadata: SendableItemMetadata,
        in metadatas: Results<RealmItemMetadata>
    ) -> NSFileProviderItemIdentifier? {
        let homeServerFilesUrl = metadata.urlBase + Account.webDavFilesUrlSuffix + metadata.userId
        let trashServerFilesUrl = metadata.urlBase + Account.webDavTrashUrlSuffix + metadata.userId + "/trash"

        if metadata.serverUrl == homeServerFilesUrl {
            return .rootContainer
        } else if metadata.serverUrl == trashServerFilesUrl {
            return .trashContainer
        }

        guard let parentDirectoryMetadata = itemMetadata(account: metadata.account, locatedAtRemoteUrl: metadata.serverUrl, in: metadatas) else {
            logger.error("Could not get item parent directory item metadata for metadata.", [.item: metadata.ocId])

            return nil
        }

        return NSFileProviderItemIdentifier(parentDirectoryMetadata.ocId)
    }

    public func parentItemIdentifierWithRemoteFallback(
        fromMetadata metadata: SendableItemMetadata,
        remoteInterface: RemoteInterface,
        account: Account
    ) async -> NSFileProviderItemIdentifier? {
        if let parentItemIdentifier = parentItemIdentifierFromMetadata(metadata) {
            return parentItemIdentifier
        }

        let readResult = await Enumerator.readServerUrl(
            metadata.serverUrl,
            account: account,
            sourceMetadata: metadata,
            remoteInterface: remoteInterface,
            dbManager: self,
            depth: .target,
            log: logger.log
        )

        guard readResult.error == nil, let parentMetadata = readResult.metadatas?.first else {
            logger.error("Could not retrieve parent item identifier remotely.", [
                .error: readResult.error,
                .item: metadata.ocId,
                .name: metadata.fileName
            ])

            return nil
        }
        return NSFileProviderItemIdentifier(parentMetadata.ocId)
    }

    private func managedMaterialisedItemMetadatas() -> Results<RealmItemMetadata> {
        itemMetadatas.where { candidate in
            let isVisitedDirectory = candidate.directory && candidate.visitedDirectory
            let isDownloadedFile = candidate.directory == false && candidate.downloaded

            return isVisitedDirectory || isDownloadedFile
        }
    }

    ///
    /// Return metadata for materialized file provider items.
    ///
    /// - Parameters:
    ///     - account: The account identifier to filter by.
    ///
    /// - Returns: An array of sendable metadata objects.
    ///
    public func materialisedItemMetadatas(account _: String) -> [SendableItemMetadata] {
        managedMaterialisedItemMetadatas().toUnmanagedResults()
    }

    ///
    /// Look up the not yet synchronized changes and deletions in the materialized items since the last given synchronization time.
    ///
    /// - Parameters:
    ///     - date: All items with a synchronization time later than this are considered.
    ///
    /// - Returns: Locally changed items in the working set grouped by "updated" and "deleted".
    ///
    public func pendingWorkingSetChanges(since date: Date) -> (updated: [SendableItemMetadata], deleted: [SendableItemMetadata]) {
        logger.debug("Gathering pending working set changes...")
        let pendingChanges = managedMaterialisedItemMetadatas().where { $0.syncTime > date }
        // Trashed rows are left out, as in the working-set scan: their parent lives in the trashbin, which the
        // working set cannot represent, so reporting them fails the whole change batch.
        var updatedItems = pendingChanges.where { !$0.deleted }.toUnmanagedResults().filter { !$0.isTrashed }
        var deletedItems = pendingChanges.where { $0.deleted }.toUnmanagedResults()

        for item in updatedItems {
            logger.debug("Found updated item.", [.item: item.ocId, .name: item.fileName])
        }

        for item in deletedItems {
            logger.debug("Found deleted item.", [.item: item.ocId, .name: item.fileName])
        }

        var updatedItemIdentifiers = Set(updatedItems.map(\.ocId))
        var deletedItemIdentifiers = Set(deletedItems.map(\.ocId))

        updatedItems // Look for changed children
            .filter {
                $0.directory // files do not have any children to look for
            }
            .map {
                $0.remotePath()
            }
            .forEach { serverUrl in
                itemMetadatas
                    .where { item in
                        RealmItemMetadata.hasServerUrl(item, equalTo: serverUrl, includingDescendants: false) &&
                            item.syncTime > date
                    }
                    .forEach { child in
                        let sendableMetadata = SendableItemMetadata(value: child)

                        if child.deleted {
                            guard deletedItemIdentifiers.contains(child.ocId) == false else {
                                return
                            }

                            deletedItemIdentifiers.insert(child.ocId)
                            deletedItems.append(sendableMetadata)
                            logger.debug("Appended deleted item to working set changes.", [.item: child.ocId, .url: serverUrl])
                        } else {
                            guard updatedItemIdentifiers.contains(child.ocId) == false else {
                                return
                            }

                            updatedItemIdentifiers.insert(child.ocId)
                            updatedItems.append(sendableMetadata)
                            logger.debug("Appended updated item to working set changes.", [.item: child.ocId, .url: serverUrl])
                        }
                    }
            }

        deletedItems // Look for deleted children recursively
            .filter {
                // Files do not have any children to look for. What is below a directory another one took the place
                // of belongs to that one.
                $0.directory && !isDirectoryRecreated(serverUrl: $0.serverUrl, fileName: $0.fileName, ocId: $0.ocId, in: ncDatabase())
            }
            .map {
                $0.remotePath()
            }
            .forEach { serverUrl in
                itemMetadatas.where { item in
                    RealmItemMetadata.hasServerUrl(item, equalTo: serverUrl, includingDescendants: true) &&
                        item.syncTime > date
                }.forEach { child in
                    guard child.isLockFileOfLocalOrigin == false else {
                        logger.info("Excluding item from deletion because it is a lock file from local origin.", [.item: child.ocId, .name: child.fileName])
                        return
                    }

                    guard !deletedItemIdentifiers.contains(child.ocId) else {
                        return
                    }

                    deletedItemIdentifiers.insert(child.ocId)
                    deletedItems.append(SendableItemMetadata(value: child))
                    logger.debug("Appended deleted item to working set changes.", [.item: child.ocId, .url: serverUrl])
                }
            }

        return (updatedItems, deletedItems)
    }
}
