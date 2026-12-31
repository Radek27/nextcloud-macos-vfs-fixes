//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit
import RealmSwift

public extension Item {
    /// > Note: The trashing parameter does not affect whether the server will trash this or not.
    /// That's out of our hands. Instead, this is used internally to properly handle the metadata
    /// update automatically when we conduct a move of an item to the trash.
    func delete(
        trashing: Bool = false,
        options: NSFileProviderDeleteItemOptions = [.recursive],
        domain: NSFileProviderDomain? = nil,
        ignoredFiles: IgnoredFilesMatcher? = nil,
        dbManager: FilesDatabaseManager
    ) async -> Error? {
        // `childItemCount` is nil both for a file and for a directory nobody has enumerated, so
        // a directory whose contents are unknown must not be treated as empty here.
        let isEmptyDirOrIsFile = !metadata.directory || childItemCount == 0

        guard trashing || isEmptyDirOrIsFile || options.contains(.recursive) else {
            return NSFileProviderError(.directoryNotEmpty)
        }

        let chunkUploadOwnerIdentifiersToDiscard = chunkUploadItemIdentifiersToDiscard(dbManager: dbManager)
        var deletionCompleted = false
        defer {
            if deletionCompleted {
                discardChunkUploads(
                    forItemIdentifiers: chunkUploadOwnerIdentifiersToDiscard,
                    usingRemoteInterface: remoteInterface,
                    dbManager: dbManager,
                    logger: logger
                )
            }
        }

        let ocId = itemIdentifier.rawValue
        let relativePath = account.filesRootRelativePath(for: metadata.remotePath())
        let isExcluded = relativePath.map { ignoredFiles?.isExcluded($0) ?? false } ?? false

        guard metadata.isLockFileOfLocalOrigin == false else {
            return await deleteLockFile(domain: domain, dbManager: dbManager)
        }

        if isFolderModeLink {
            let error = await deleteFolderModeLink(dbManager: dbManager)
            deletionCompleted = error == nil
            return error
        }

        if dbManager.isItemExcludedFromSync(ocId: ocId) {
            logger.info("Item deletion follows an exclusion from sync. Will delete from local database with no remote effect.", [.item: itemIdentifier, .name: filename])

            guard handleMetadataDeletion() else {
                return NSFileProviderError(.cannotSynchronize)
            }

            guard dbManager.removeExcludedFromSyncMarker(ocId: ocId) else {
                return NSFileProviderError(.cannotSynchronize)
            }

            deletionCompleted = true
            return nil
        }

        guard !isExcluded else {
            logger.info("File is in the ignore list. Will delete from local database with no remote effect.", [.item: itemIdentifier, .name: filename])
            deletionCompleted = true
            dbManager.deleteItemMetadata(ocId: ocId)
            return nil
        }

        var serverFileNameUrl = metadata.remotePath()

        guard serverFileNameUrl != "" else {
            return NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)
        }

        guard metadata.classFile != "lock", !isLockFileName(metadata.fileName) else {
            return await deleteLockFile(domain: domain, dbManager: dbManager)
        }

        // Trash entries may have a server-assigned name after a filename collision. Resolve the
        // current name before permanently deleting the item.
        let isTrashbinPurge = !trashing && metadata.serverUrl.hasPrefix(account.trashUrl)
        var usedAuthoritativeTrashbinPath = false
        if isTrashbinPurge {
            switch await resolveTrashbinItemRemotePath(domain: domain) {
                case let .resolved(resolvedUrl):
                    serverFileNameUrl = resolvedUrl
                    usedAuthoritativeTrashbinPath = true
                case .alreadyGone:
                    logger.info(
                        "Trashbin item no longer present in a fresh trash listing; treating permanent delete as already complete.",
                        [.item: ocId, .name: filename]
                    )
                    guard handleMetadataDeletion() else {
                        return NSFileProviderError(.cannotSynchronize)
                    }
                    deletionCompleted = true
                    return nil
                case .unresolved:
                    logger.info(
                        "Could not resolve the trashbin item's server name from a fresh listing; falling back to the stored path.",
                        [.item: ocId, .url: serverFileNameUrl]
                    )
            }
        }

        let (_, _, error) = await remoteInterface.delete(
            remotePath: serverFileNameUrl,
            account: account,
            options: .init(),
            taskHandler: { task in
                if let domain {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: self.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard error == .success else {
            // Treat 404s as success unless a trash purge used an unresolved fallback path.
            // That path may be stale when the server renamed a colliding trash entry.
            let canTreatMissingItemAsSuccess = !isTrashbinPurge || usedAuthoritativeTrashbinPath
            if error.isNotFoundError, canTreatMissingItemAsSuccess {
                logger.info(
                    "Delete returned 404; treating the item as already gone.",
                    [.item: ocId, .url: serverFileNameUrl]
                )
                guard handleMetadataDeletion() else {
                    return NSFileProviderError(.cannotSynchronize)
                }
                deletionCompleted = true
                return nil
            }
            logger.error("Could not delete item.", [.item: ocId, .url: serverFileNameUrl, .error: error])
            return error.fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier)
        }

        logger.info("Successfully deleted item.", [.item: ocId, .url: serverFileNameUrl])
        deletionCompleted = true

        if isTrashbinPurge, metadata.serverUrl == account.trashUrl {
            await TrashbinListingCache.shared.remove(ocId: metadata.ocId, fileId: metadata.fileId, account: account.ncKitAccount, remoteInterface: remoteInterface)
        }

        guard trashing else {
            handleMetadataDeletion()
            return nil
        }

        return handleMetadataTrashModification()
    }

    internal func chunkUploadItemIdentifiersToDiscard(dbManager: FilesDatabaseManager) -> [String] {
        guard metadata.directory else {
            return [metadata.ocId]
        }

        let directoryRemotePath = metadata.remotePath()
        let itemAccount = metadata.account
        return dbManager.itemMetadatas
            .where {
                $0.directory == false &&
                    $0.account == itemAccount &&
                    // Keep chunks for in-progress or failed uploads that recursive metadata deletion
                    // deliberately preserves.
                    $0.status < Status.inUpload.rawValue &&
                    RealmItemMetadata.hasServerUrl(
                        $0,
                        equalTo: directoryRemotePath,
                        includingDescendants: true
                    )
            }
            .map(\.ocId)
    }

    @discardableResult
    private func handleMetadataDeletion() -> Bool {
        let ocId = metadata.ocId

        if metadata.directory {
            return dbManager.deleteDirectoryAndSubdirectoriesMetadata(ocId: ocId) != nil
        }

        return dbManager.deleteItemMetadata(ocId: ocId)
    }

    /// NOTE: the trashing metadata modification procedure here is rough. You SHOULD run a rescan of
    /// the trash in order to ensure you are getting a correct picture of the item's current remote
    /// state! This is important particularly for receiving the correct trash bin filename in case of
    /// there being a previous item in the trash with the same name, prompting the server to rename
    /// the newly-trashed target item
    private func handleMetadataTrashModification() -> Error? {
        let ocId = metadata.ocId

        if metadata.directory {
            _ = dbManager.renameDirectoryAndPropagateToChildren(
                ocId: ocId,
                newServerUrl: account.trashUrl,
                newFileName: filename
            )
        } else {
            dbManager.renameItemMetadata(ocId: ocId, newServerUrl: account.trashUrl, newFileName: filename)
        }

        // A scan running meanwhile finds the item missing at its old location and marks its row deleted or removes it.
        // The item is in the trash though, so it is stored there in any case.
        var metadata = dbManager.itemMetadata(ocId: ocId) ?? self.metadata
        metadata.serverUrl = account.trashUrl
        metadata.fileName = filename
        metadata.deleted = false
        metadata.trashbinFileName = filename
        metadata.trashbinDeletionTime = Date()
        metadata.trashbinOriginalLocation = String(self.metadata.serverUrl + "/" + filename).replacingOccurrences(of: account.davFilesUrl + "/", with: "")
        dbManager.addItemMetadata(metadata)

        return nil
    }

    /// Outcome of resolving the true server path for a trashbin item about to be permanently deleted.
    enum TrashbinItemRemotePathResolution: Sendable {
        /// The item was found in the remote trash; the associated URL is the correct DELETE target
        /// (including any server-assigned ".d<deletion-timestamp>" suffix).
        case resolved(String)
        /// The item is no longer present in the remote trash — already permanently removed.
        case alreadyGone
        /// The trash listing itself failed (e.g. transient error); the caller should fall back.
        case unresolved
    }

    /// Look up the item's current entry in the remote trash and return the correct DELETE URL.
    ///
    /// The database may hold a "rough" plain trashbin filename (see ``handleMetadataTrashModification()``),
    /// but the server names collided trash entries `"<name>.d<deletion-timestamp>"`. Matching the fresh
    /// listing by `ocId`/`fileId` (the server sometimes returns the `fileId` as the trash `ocId`, mirroring
    /// ``Item/trash(_:account:dbManager:domain:log:)``) yields the real on-server name.
    ///
    /// The listing holds only the items directly in the trash, so an item inside a trashed folder is found through that folder.
    private func resolveTrashbinItemRemotePath(
        domain: NSFileProviderDomain?
    ) async -> TrashbinItemRemotePathResolution {
        let account = account
        let remoteInterface = remoteInterface
        let itemIdentifier = itemIdentifier
        let fetch: @Sendable () async -> [NKTrash]? = {
            let (_, items, _, error) = await remoteInterface.listingTrashAsync(
                filename: nil,
                showHiddenFiles: true,
                account: account.ncKitAccount,
                options: .init(),
                taskHandler: { task in
                    if let domain {
                        NSFileProviderManager(for: domain)?.register(
                            task,
                            forItemWithIdentifier: itemIdentifier,
                            completionHandler: { _ in }
                        )
                    }
                }
            )

            return error == .success ? (items ?? []) : nil
        }

        let topLevelEntry = TrashEntryMatching.topLevelEntry(ofServerUrl: metadata.serverUrl, account: account)
        let topLevelMetadata = topLevelEntry.map { entry in
            dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: account.trashUrl + "/" + entry.name)
        } ?? metadata
        var fresh = false

        while true {
            guard let listing = await TrashbinListingCache.shared.listing(account: account.ncKitAccount, remoteInterface: remoteInterface, fresh: fresh, fetch: fetch) else {
                return .unresolved
            }

            let match = listing.items.first { item in topLevelMetadata.map { TrashEntryMatching.isSame(item, $0) } ?? false }
                ?? topLevelEntry.flatMap { entry in listing.items.first { $0.fileName == entry.name } }

            if let match {
                let pathInside = topLevelEntry.map { $0.rest + "/" + metadata.fileName } ?? ""
                return .resolved(account.trashUrl + "/" + match.fileName + pathInside)
            }

            // Only a fresh listing can tell that the item is gone: a shared one predates items trashed since.
            guard listing.isFresh else {
                fresh = true
                continue
            }

            return .alreadyGone
        }
    }
}
