//  SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import RealmSwift

public extension FilesDatabaseManager {
    private func fullServerPathUrl(for metadata: any ItemMetadata) -> String {
        if metadata.ocId == NSFileProviderItemIdentifier.rootContainer.rawValue {
            metadata.serverUrl
        } else {
            metadata.serverUrl + "/" + metadata.fileName
        }
    }

    func childItems(directoryMetadata: SendableItemMetadata) -> [SendableItemMetadata] {
        let directoryServerUrl = fullServerPathUrl(for: directoryMetadata)
        return itemMetadatas
            .where { item in
                RealmItemMetadata.hasServerUrl(item, equalTo: directoryServerUrl, includingDescendants: true)
            }
            .toUnmanagedResults()
    }

    ///
    /// Immediate children of a directory — i.e. items whose parent ``serverUrl``
    /// equals the directory's full path. Unlike ``childItems(directoryMetadata:)``
    /// this does not recurse into descendants.
    ///
    func immediateChildItems(directoryMetadata: SendableItemMetadata) -> [SendableItemMetadata] {
        let directoryServerUrl = fullServerPathUrl(for: directoryMetadata)

        return itemMetadatas
            .where { item in
                RealmItemMetadata.hasServerUrl(item, equalTo: directoryServerUrl, includingDescendants: false)
            }
            .toUnmanagedResults()
    }

    ///
    /// The number of **direct** children of a directory, as vended by `Item.childItemCount`,
    /// excluding tombstones, other accounts' rows and the container's own row, which for the root
    /// carries the same `serverUrl` its children do.
    ///
    func childItemCount(directoryMetadata: SendableItemMetadata) -> Int {
        let directoryServerUrl = fullServerPathUrl(for: directoryMetadata)
        let account = directoryMetadata.account
        let ocId = directoryMetadata.ocId
        return itemMetadatas
            .where { item in
                item.account == account &&
                    item.deleted == false &&
                    item.ocId != ocId &&
                    RealmItemMetadata.hasServerUrl(item, equalTo: directoryServerUrl, includingDescendants: false)
            }
            .count
    }

    ///
    /// Whether `directoryMetadata` holds at least one **evictable descendant file**:
    /// a non-directory row under the directory's path that is downloaded, not
    /// soft-deleted, and NOT individually pinned via "Always keep downloaded".
    ///
    /// Gates the "Remove downloaded items" folder action and folds into the
    /// directory's `itemVersion` (#10085). The clauses:
    /// - `directory == false`: only files carry real materialized payload; a
    ///   sub-directory's `visitedDirectory` means "enumerated", not "downloaded".
    /// - `deleted == false`: a stale tombstone must not count as removable content.
    /// - `keepDownloaded == false`: a descendant the user explicitly pinned is not
    ///   removable — offering to remove it would be wrong, and evicting a
    ///   strict-pinned item is refused by the framework with -2008 NonEvictable
    ///   (#9891). Pinning propagates the flag to every descendant, so this also
    ///   excludes items strict-pinned via an ancestor.
    /// The `+ "/"` on the prefix branch keeps a sibling like `.../folderX` from
    /// matching the directory `.../folder`.
    ///
    /// Uses `.first` for a bounded, early-out existence check — Realm evaluates
    /// the query lazily and does not build the full descendant result set.
    ///
    func hasEvictableDescendantFile(directoryMetadata: SendableItemMetadata) -> Bool {
        let directoryServerUrl = fullServerPathUrl(for: directoryMetadata)
        return itemMetadatas
            .where {
                $0.downloaded == true &&
                    $0.directory == false &&
                    $0.deleted == false &&
                    $0.keepDownloaded == false &&
                    RealmItemMetadata.hasServerUrl($0, equalTo: directoryServerUrl, includingDescendants: true)
            }
            .first != nil
    }

    /// Whether the folders above this item have something to remove because of it: it is a downloaded, unpinned file or
    /// a folder holding one.
    func isOrHoldsEvictableFile(_ metadata: SendableItemMetadata) -> Bool {
        guard !metadata.deleted, !metadata.isTrashed else { return false }

        return metadata.directory
            ? hasEvictableDescendantFile(directoryMetadata: metadata)
            : metadata.downloaded && !metadata.keepDownloaded
    }

    ///
    /// Identifiers of every evictable descendant file of `directoryMetadata`
    /// (same predicate as ``hasEvictableDescendantFile(directoryMetadata:)``).
    ///
    /// Used by the folder "Remove downloaded items" handler to evict descendants
    /// individually rather than calling `evictItem` on the directory: this honors
    /// any individually-pinned descendant (left materialized) and never asks the
    /// framework to evict strict-pinned content, avoiding -2008 NonEvictable
    /// (#9891, #10085).
    ///
    func evictableDescendantFileIdentifiers(directoryMetadata: SendableItemMetadata) -> [NSFileProviderItemIdentifier] {
        let directoryServerUrl = fullServerPathUrl(for: directoryMetadata)
        return itemMetadatas
            .where {
                $0.directory == false &&
                    $0.downloaded == true &&
                    $0.deleted == false &&
                    $0.keepDownloaded == false &&
                    RealmItemMetadata.hasServerUrl($0, equalTo: directoryServerUrl, includingDescendants: true)
            }
            .map { NSFileProviderItemIdentifier($0.ocId) }
    }

    /// The `ocId` of every downloaded, unpinned file.
    func evictableFileOcIds() -> [String] {
        Array(itemMetadatas
            .where { $0.downloaded == true && $0.directory == false && $0.deleted == false && $0.keepDownloaded == false }
            .map(\.ocId))
    }

    ///
    /// The identifiers of every ancestor container of each given **file**, up to
    /// and including the root container.
    ///
    /// A folder's `displayEvict` ("Remove download") visibility depends on whether
    /// it holds a materialized descendant file, so when a file materializes or is
    /// evicted the framework's cached snapshot of each container on the path to
    /// the root must be refreshed (#10085). The root container is included so its
    /// "Remove download" can evict everything materialized in the domain —
    /// symmetric with pinning the whole file provider "Always keep downloaded".
    /// This returns the set to nudge; the framework signaling is the extension's
    /// job. Non-file ocIds are ignored — only a file's materialization state feeds
    /// an ancestor's `displayEvict`.
    ///
    /// The trash container is excluded: trashed items are not subject to
    /// on-demand eviction. `parentItemIdentifierFromMetadata` maps the account
    /// root to `.rootContainer`, which terminates the walk cleanly.
    ///
    /// With `includingFolders`, folders are not ignored: their ancestors are returned too, without the folder itself.
    /// Meant for moved folders which hold downloaded files.
    ///
    func ancestorContainerIdentifiers(ofFileItemsWithOcIds ocIds: Set<String>, includingFolders: Bool = false) -> Set<NSFileProviderItemIdentifier> {
        guard !ocIds.isEmpty else { return [] }

        // One Realm snapshot and two queries in total, instead of two lookups (each refreshing
        // the Realm) per folder level per file. A file's ancestors are the prefixes of its
        // `serverUrl`, so their locations are derived from the string and fetched in one go.
        let database = ncDatabase()
        let files = database.objects(RealmItemMetadata.self)
            .where { $0.ocId.in(Array(ocIds)) && ($0.directory == false || $0.directory == includingFolders) }
        // Copied first: the lookups below refresh the Realm, and reading a row deleted since then is a crash.
        let locations = Array(files.map { (urlBase: $0.urlBase, userId: $0.userId, serverUrl: $0.serverUrl) })

        // For every file: its ancestor URLs from the nearest folder upwards, ending at the
        // account root (exclusive). Files at the top of the trash are skipped: not evictable.
        var chains = [(urls: [String], reachesRoot: Bool)]()
        var parentUrls = Set<String>()
        var names = Set<String>()
        var packagesByHomeUrl = [String: PresentedPackages]()

        for (urlBase, userId, serverUrl) in locations {
            let homeUrl = urlBase + Account.webDavFilesUrlSuffix + userId
            let trashUrl = urlBase + Account.webDavTrashUrlSuffix + userId + "/trash"
            guard serverUrl != trashUrl else { continue }

            // The system knows nothing inside a package, so there is nothing there to refresh.
            let insidePackage = packagesByHomeUrl[homeUrl, default: PresentedPackages(dbManager: self, homeUrl: homeUrl)]
                .containsOrIs(folderUrl: serverUrl)
            guard !insidePackage else { continue }

            var urls = [String]()
            var url = serverUrl
            var reachesRoot = false

            while true {
                if url == homeUrl {
                    reachesRoot = true
                    break
                }
                guard let slash = url.lastIndex(of: "/"), !url[..<slash].hasSuffix("/"), slash != url.startIndex else { break }
                let parent = String(url[..<slash])
                urls.append(url)
                parentUrls.insert(parent.precomposedStringWithCanonicalMapping)
                names.insert(String(url[url.index(after: slash)...]).precomposedStringWithCanonicalMapping)
                url = parent
            }

            chains.append((urls, reachesRoot))
        }

        var directoryOcIds = [String: String]()
        if !parentUrls.isEmpty {
            let directories = database.objects(RealmItemMetadata.self).where {
                $0.directory == true
                    && $0.normalizedFileName.in(Array(names))
                    && $0.normalizedServerUrl.in(Array(parentUrls))
            }
            for directory in directories {
                directoryOcIds[directory.normalizedServerUrl + "/" + directory.normalizedFileName] = directory.ocId
            }
        }

        var ancestors = Set<NSFileProviderItemIdentifier>()

        for chain in chains {
            var complete = true
            for url in chain.urls {
                // Stop at the first unknown folder, as the per-level walk did.
                guard let ocId = directoryOcIds[url.precomposedStringWithCanonicalMapping] else {
                    complete = false
                    break
                }
                ancestors.insert(NSFileProviderItemIdentifier(ocId))
            }
            if complete, chain.reachesRoot {
                ancestors.insert(.rootContainer)
            }
        }

        return ancestors
    }

    ///
    /// Whether the folder at `folderUrl` is held by the system as a package or is inside one, see ``PresentedPackages``,
    /// which is the one to use for many folders.
    ///
    func isPresentedPackageOrInsideOne(folderUrl: String, homeUrl: String) -> Bool {
        var packages = PresentedPackages(dbManager: self, homeUrl: homeUrl)
        return packages.containsOrIs(folderUrl: folderUrl)
    }

    func parentDirectoryMetadataForItem(_ itemMetadata: SendableItemMetadata) -> SendableItemMetadata? {
        self.itemMetadata(account: itemMetadata.account, locatedAtRemoteUrl: itemMetadata.serverUrl)
    }

    func directoryMetadata(ocId: String) -> SendableItemMetadata? {
        if let metadata = itemMetadatas.where({ $0.ocId == ocId && $0.directory }).first {
            return SendableItemMetadata(value: metadata)
        }

        return nil
    }

    ///
    /// Mark a directory and the items below it deleted.
    ///
    /// Items with a pending upload and lock files of local origin are kept.
    ///
    /// - Parameters:
    ///   - ocId: The directory.
    ///   - keeping: Items below the directory to keep as well, such as ones found at another location meanwhile.
    ///
    /// - Returns: The rows as they were before they were marked deleted, the directory first; `nil` when the directory
    ///   is not known.
    ///
    func deleteDirectoryAndSubdirectoriesMetadata(
        ocId: String,
        keeping: Set<String> = []
    ) -> [SendableItemMetadata]? {
        guard let directoryMetadata = itemMetadatas
            .where({ $0.ocId == ocId && $0.directory })
            .first
        else {
            logger.error("Could not find directory metadata for ocId. Not proceeding with deletion.", [.item: ocId])
            return nil
        }

        let directoryMetadataCopy = SendableItemMetadata(value: directoryMetadata)
        let directoryOcId = directoryMetadata.ocId
        let directoryUrlPath = directoryMetadata.serverUrl + "/" + directoryMetadata.fileName
        let directoryAccount = directoryMetadata.account
        let directoryEtag = directoryMetadata.etag

        logger.debug("Deleting root directory metadata in recursive delete.", [.eTag: directoryEtag, .item: directoryMetadata.ocId, .url: directoryUrlPath])

        let database = ncDatabase()
        var deletedMetadatas: [SendableItemMetadata] = [directoryMetadataCopy]

        // The items below are found by path. Once another directory took this one's place, they belong to that one.
        let results: [RealmItemMetadata] = if isRecreated(directoryMetadata, in: database) {
            []
        } else {
            Array(itemMetadatas.where { item in
                item.account == directoryAccount &&
                    RealmItemMetadata.hasServerUrl(item, equalTo: directoryUrlPath, includingDescendants: true)
            })
        }

        // TODO: Parent is deleted even when a child upload is pending. The child will
        // orphan after upload. Follow-up: defer parent deletion or re-parent after upload.
        var childrenToDelete: [RealmItemMetadata] = []
        for result in results where !keeping.contains(result.ocId) {
            if result.status >= Status.inUpload.rawValue {
                // Preserve the child metadata and its resumable chunks. Item deletion applies
                // the same status boundary when deciding which descendant chunks to clean up.
                logger.info("Skipping deletion of child with pending upload.", [.item: result.ocId])
                continue
            }
            if result.isLockFileOfLocalOrigin {
                logger.info("Skipping deletion of local-origin lock file during directory delete.", [.item: result.ocId, .name: result.fileName])
                continue
            }
            childrenToDelete.append(result)
        }

        // One transaction for the directory and all children: each commit costs time in proportion to the size of the
        // database, so a commit per item keeps the write lock busy for minutes when a large folder is deleted.
        do {
            var inactiveItemMetadatas: [SendableItemMetadata] = []
            try database.write {
                if !directoryMetadata.isInvalidated {
                    directoryMetadata.deleted = true
                }

                // A child removed from the database meanwhile can no longer be written to.
                for child in childrenToDelete where !child.isInvalidated {
                    inactiveItemMetadatas.append(SendableItemMetadata(value: child))
                    child.deleted = true
                }
            }
            deletedMetadatas.append(contentsOf: inactiveItemMetadatas)
        } catch {
            logger.error("Failure to delete directory metadata in recursive delete.", [.error: error, .eTag: directoryEtag, .item: directoryOcId, .url: directoryUrlPath])
            return nil
        }

        logger.debug("Completed deletions in directory recursive delete.", [.eTag: directoryEtag, .item: directoryOcId, .url: directoryUrlPath])

        return deletedMetadatas
    }

    func renameDirectoryAndPropagateToChildren(
        ocId: String, newServerUrl: String, newFileName: String
    ) -> [SendableItemMetadata]? {
        guard let directoryMetadata = itemMetadatas
            .where({ $0.ocId == ocId && $0.directory })
            .first
        else {
            logger.error("Could not find a directory with ocID \(ocId), cannot proceed with recursive renaming.", [.item: ocId])
            return nil
        }

        let oldItemServerUrl = directoryMetadata.serverUrl
        let oldItemFilename = directoryMetadata.fileName
        let account = directoryMetadata.account
        let oldDirectoryServerUrl = oldItemServerUrl + "/" + oldItemFilename
        let newDirectoryServerUrl = newServerUrl + "/" + newFileName
        renameItemMetadata(ocId: ocId, newServerUrl: newServerUrl, newFileName: newFileName)
        logger.debug("Renamed root renaming directory from \"\(oldDirectoryServerUrl)\" to \"\(newDirectoryServerUrl)\".", [.item: ocId])

        do {
            let database = ncDatabase()
            try database.write {
                renameDirectoryDescendants(
                    from: oldDirectoryServerUrl,
                    to: newDirectoryServerUrl,
                    account: account,
                    in: database
                )
            }
        } catch {
            logger.error("Could not rename directory metadata.", [.error: error, .item: ocId, .url: newServerUrl])
            return nil
        }

        return itemMetadatas
            .where { item in
                item.account == account &&
                    RealmItemMetadata.hasServerUrl(item, equalTo: newDirectoryServerUrl, includingDescendants: true)
            }
            .toUnmanagedResults()
    }

    func renameDirectoryDescendants(
        from oldDirectoryServerUrl: String,
        to newDirectoryServerUrl: String,
        account: String,
        in database: Realm
    ) {
        let children = database.objects(RealmItemMetadata.self).where { item in
            item.account == account
                && RealmItemMetadata.hasServerUrl(item, equalTo: oldDirectoryServerUrl, includingDescendants: true)
        }
        for child in Array(children) {
            let oldServerUrl = child.serverUrl
            let movedServerUrl = oldServerUrl.replacingOccurrences(
                of: oldDirectoryServerUrl,
                with: newDirectoryServerUrl
            )
            child.updateLocation(serverUrl: movedServerUrl, fileName: child.fileName)
            child.lockToken = nil
            logger.debug("Updated the cached path of a moved descendant.", [.item: child.ocId, .url: movedServerUrl])
        }
    }

    ///
    /// Move the items below a directory along with it, when a listing found the directory in another folder than the
    /// database has it in.
    ///
    /// The row of the directory may be marked deleted, because the folder it left was read first. Must be called in a
    /// write transaction, before the new location of the directory is written.
    ///
    func moveDescendants(ofMovedDirectory directory: SendableItemMetadata, in database: Realm) {
        guard let row = database.object(ofType: RealmItemMetadata.self, forPrimaryKey: directory.ocId),
              row.directory,
              !row.isTrashed,
              !row.hasSameRemotePath(as: directory.remotePath()),
              !isRecreated(row, in: database)
        else {
            return
        }

        renameDirectoryDescendants(from: row.remotePath(), to: directory.remotePath(), account: row.account, in: database)
    }
}

extension FilesDatabaseManager {
    /// Whether a live directory other than the deleted directory took its location, so what is below that location belongs to that directory. A file cannot hold anything, so one at the location leaves what is below to the deleted directory.
    func isRecreated(_ deletedDirectory: RealmItemMetadata, in database: Realm) -> Bool {
        isDirectoryRecreated(serverUrl: deletedDirectory.serverUrl, fileName: deletedDirectory.fileName, ocId: deletedDirectory.ocId, in: database)
    }

    /// See ``isRecreated(_:in:)``.
    func isDirectoryRecreated(serverUrl: String, fileName: String, ocId: String, in database: Realm) -> Bool {
        !database.objects(RealmItemMetadata.self).where { item in
            RealmItemMetadata.hasLocation(item, serverUrl: serverUrl, fileName: fileName)
                && item.directory
                && !item.deleted
                && item.ocId != ocId
        }.isEmpty
    }

    ///
    /// The addresses of the folders which directly hold uploaded items marked deleted, and of all folders above them.
    ///
    /// Such a mark goes away soon: with the row once the system accepted the deletion, or when a listing finds the
    /// item on the server. A mark that stays is wrong or was never reported, and its folder has to be listed to tell.
    ///
    func pathsOfFoldersWithDeletedItems(account: String) -> Set<String> {
        let folders = Set(ncDatabase().objects(RealmItemMetadata.self)
            .where { $0.account == account && $0.deleted && $0.uploaded }
            .filter { !$0.isTrashed }
            .map { $0.serverUrl.precomposedStringWithCanonicalMapping })
        var paths = Set<String>()

        for folder in folders {
            var path = folder[...]
            while !path.isEmpty, paths.insert(String(path)).inserted, let slash = path.lastIndex(of: "/") {
                path = path[..<slash]
            }
        }

        return paths
    }
}
