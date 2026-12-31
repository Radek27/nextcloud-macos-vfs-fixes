//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import NextcloudKit

extension Item {
    /// Note: When handling trashing, the server handles filename conflicts for us
    static func trash(
        _ modifiedItem: Item,
        account: Account,
        dbManager: FilesDatabaseManager,
        domain: NSFileProviderDomain?,
        log: any FileProviderLogging
    ) async -> (Item, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        // Read before the server moves the folder: from then on a scan of its old location finds it missing, and the rows
        // of its contents can be removed at any time.
        let children = modifiedItem.metadata.directory
            ? dbManager.childItems(directoryMetadata: modifiedItem.metadata).filter { !$0.deleted }
            : []

        let deleteError = await modifiedItem.delete(trashing: true, domain: domain, dbManager: dbManager)

        guard deleteError == nil else {
            logger.error("Error attempting to move item into trash.", [.name: modifiedItem.filename, .error: deleteError])
            return (modifiedItem, deleteError)
        }

        let ocId = modifiedItem.itemIdentifier.rawValue

        guard let dirtyMetadata = dbManager.itemMetadata(ocId: ocId) else {
            logger.error("Could not correctly process trashing results, dirty metadata not found.", [.item: ocId, .name: modifiedItem.filename])
            return (modifiedItem, NSFileProviderError(.cannotSynchronize))
        }

        dbManager.restoreContents(children, ofFolderMovedFrom: modifiedItem.metadata.remotePath(), to: dirtyMetadata.remotePath())
        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: modifiedItem.remoteInterface, candidate: dirtyMetadata.contentType)

        let dirtyItem = await Item(
            metadata: dirtyMetadata,
            parentItemIdentifier: .trashContainer,
            account: account,
            remoteInterface: modifiedItem.remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: modifiedItem.remoteInterface.supportsTrash(account: account),
            log: log
        )

        // The server may have renamed the trashed file so we need to scan the entire trash
        let (_, files, _, error) = await modifiedItem.remoteInterface.listingTrashAsync(
            filename: nil,
            showHiddenFiles: true,
            account: account.ncKitAccount,
            options: .init(),
            taskHandler: { task in
                if let domain {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: modifiedItem.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard error == .success else {
            logger.error("Received error from post-trashing remote scan.", [.error: error])

            return (dirtyItem, error.fileProviderError)
        }

        guard let targetItemNKTrash = files?.first(
            where: { TrashEntryMatching.isSame($0, modifiedItem.metadata) }
        )
        else {
            logger.error("Did not find trashed item in trash, asking for a rescan.", [.item: modifiedItem])
            return (dirtyItem, NSFileProviderError(.unsyncedEdits))
        }

        var postDeleteMetadata = targetItemNKTrash.toItemMetadata(account: account)
        postDeleteMetadata.ocId = modifiedItem.itemIdentifier.rawValue
        postDeleteMetadata.isExecutable = modifiedItem.metadata.isExecutable
        if postDeleteMetadata.fileId.isEmpty {
            postDeleteMetadata.fileId = modifiedItem.metadata.fileId
        }

        // The server names trashed items anew. What is inside a folder has to follow, also what the listing below does
        // not match or when it fails: its stored location would otherwise not exist on the server.
        if dirtyMetadata.directory, dirtyMetadata.fileName != postDeleteMetadata.fileName {
            _ = dbManager.renameDirectoryAndPropagateToChildren(ocId: ocId, newServerUrl: postDeleteMetadata.serverUrl, newFileName: postDeleteMetadata.fileName)
        }

        dbManager.addItemMetadata(postDeleteMetadata)
        dbManager.restoreContents(children, ofFolderMovedFrom: modifiedItem.metadata.remotePath(), to: postDeleteMetadata.remotePath())

        let postDeleteItem = await Item(
            metadata: postDeleteMetadata,
            parentItemIdentifier: .trashContainer,
            account: account,
            remoteInterface: modifiedItem.remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: modifiedItem.remoteInterface.supportsTrash(account: account),
            log: log
        )

        // Now we can directly update info on the child items
        let (_, childFiles, _, childError) = await modifiedItem.remoteInterface.enumerate(
            remotePath: postDeleteMetadata.serverUrl + "/" + postDeleteMetadata.fileName,
            depth: EnumerateDepth.targetAndAllChildren, // Just do it in one go
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: { task in
                if let domain {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: modifiedItem.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard childError == .success else {
            logger.error("Received error or files from post-trashing child items remote scan.", [.error: childError])
            return (postDeleteItem, childError.fileProviderError)
        }

        // Update state of child files, saved in one write below: each commit costs time in proportion to the size of the
        // database, so a commit per child keeps the write lock busy for a long time when a large folder is trashed.
        var childMetadatas: [SendableItemMetadata] = []

        for file in childFiles.dropFirst() { // The first is the target path, already scanned
            var metadata = file.toItemMetadata()

            guard let original = children
                .first(where: { TrashEntryMatching.isSame(remoteOcId: metadata.ocId, remoteFileId: metadata.fileId, localOcId: $0.ocId, localFileId: $0.fileId) })
            else {
                logger.info("Skipping post-trash child item metadata. Could not find matching existing item in database, cannot do ocId correction.", [.name: metadata.fileName])
                continue
            }

            metadata.ocId = original.ocId // Give original id back
            metadata.isExecutable = original.isExecutable
            if metadata.fileId.isEmpty {
                metadata.fileId = original.fileId
            }
            childMetadatas.append(metadata)
        }

        dbManager.addItemMetadatas(childMetadatas)

        return (postDeleteItem, nil)
    }

    /// Note: When restoring from the trash, the server handles filename conflicts for us
    static func restoreFromTrash(
        _ modifiedItem: Item,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        domain _: NSFileProviderDomain?,
        log: any FileProviderLogging
    ) async -> (Item, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        func finaliseRestore(target: NKFile) async -> (Item, Error?) {
            var restoredItemMetadata = target.toItemMetadata()
            restoredItemMetadata.isExecutable = modifiedItem.metadata.isExecutable

            guard let parentItemIdentifier = await dbManager.parentItemIdentifierWithRemoteFallback(
                fromMetadata: restoredItemMetadata,
                remoteInterface: remoteInterface,
                account: account
            ) else {
                logger.error("Could not find parent item identifier for \(originalLocation)")
                return (modifiedItem, NSFileProviderError(.cannotSynchronize))
            }

            if restoredItemMetadata.directory {
                _ = dbManager.renameDirectoryAndPropagateToChildren(
                    ocId: restoredItemMetadata.ocId,
                    newServerUrl: restoredItemMetadata.serverUrl,
                    newFileName: restoredItemMetadata.fileName
                )
            }

            dbManager.addItemMetadata(restoredItemMetadata)
            let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: restoredItemMetadata.contentType)

            return await (Item(
                metadata: restoredItemMetadata,
                parentItemIdentifier: parentItemIdentifier,
                account: account,
                remoteInterface: modifiedItem.remoteInterface,
                dbManager: dbManager,
                displayFileActions: displayFileActions,
                remoteSupportsTrash: modifiedItem.remoteInterface.supportsTrash(account: account),
                log: log
            ), nil)
        }

        var trashbinOriginalLocation = modifiedItem.metadata.trashbinOriginalLocation
        var (_, _, restoreError) = await modifiedItem.remoteInterface.restoreFromTrash(
            filename: modifiedItem.metadata.fileName,
            account: account,
            options: .init(),
            taskHandler: { _ in }
        )

        // The server names trashed items anew, and that name is unknown when the item was not found in the trash right
        // after it was moved there.
        if restoreError.isNotFoundError {
            let (_, entries, _, listingError) = await modifiedItem.remoteInterface.listingTrashAsync(filename: nil, showHiddenFiles: true, account: account.ncKitAccount, options: .init(), taskHandler: { _ in })
            if listingError == .success,
               let entry = entries?.first(where: { TrashEntryMatching.isSame($0, modifiedItem.metadata) }),
               entry.fileName != modifiedItem.metadata.fileName
            {
                logger.info("The item has another name in the server's trash. Restoring it from there.", [.item: modifiedItem.itemIdentifier, .name: entry.fileName])
                trashbinOriginalLocation = entry.trashbinOriginalLocation
                (_, _, restoreError) = await modifiedItem.remoteInterface.restoreFromTrash(filename: entry.fileName, account: account, options: .init(), taskHandler: { _ in })
            }
        }

        guard restoreError == .success else {
            logger.error("Could not restore item from trash.", [.name: modifiedItem.filename, .error: restoreError.errorDescription])
            return (modifiedItem, restoreError.fileProviderError)
        }

        guard trashbinOriginalLocation != "" else {
            logger.error("Could not scan restored item. The trashed file's original location is invalid.", [.name: modifiedItem.filename])
            return (modifiedItem, NSFileProviderError(.unsyncedEdits))
        }

        let originalLocation = account.davFilesUrl + "/" + trashbinOriginalLocation

        let (_, files, _, enumerateError) = await modifiedItem.remoteInterface.enumerate(
            remotePath: originalLocation,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: { _ in }
        )

        guard enumerateError == .success, !files.isEmpty, let target = files.first else {
            logger.error(
                """
                Could not scan restored state of file \(originalLocation)
                Received error: \(enumerateError.errorDescription)
                Files: \(files.count)
                """
            )

            return (modifiedItem, NSFileProviderError(.unsyncedEdits))
        }

        guard target.ocId == modifiedItem.itemIdentifier.rawValue else {
            logger.info("Restored item at location does not match name (it is likely that when restoring from the trash, there was another identical item).", [.name: modifiedItem.filename, .url: originalLocation])

            guard let finalSlashIndex = originalLocation.lastIndex(of: "/") else {
                return (modifiedItem, NSFileProviderError(.cannotSynchronize))
            }

            var parentDirectoryRemotePath = originalLocation
            parentDirectoryRemotePath.removeSubrange(finalSlashIndex ..< originalLocation.endIndex)

            logger.info("Scanning parent folder at \(parentDirectoryRemotePath) for current state of item restored from trash.")

            let (_, files, _, folderScanError) = await modifiedItem.remoteInterface.enumerate(
                remotePath: parentDirectoryRemotePath,
                depth: .targetAndDirectChildren,
                showHiddenFiles: true,
                includeHiddenFiles: [],
                requestBody: nil,
                account: account,
                options: .init(),
                taskHandler: { _ in }
            )

            guard folderScanError == .success else {
                logger.error(
                    """
                    Scanning parent folder at \(parentDirectoryRemotePath)
                    returned error: \(folderScanError.errorDescription)
                    """
                )
                return (modifiedItem, NSFileProviderError(.cannotSynchronize))
            }

            guard let actualTarget = files.first(
                where: { $0.ocId == modifiedItem.itemIdentifier.rawValue }
            ) else {
                logger.error(
                    """
                    Scanning parent folder at \(parentDirectoryRemotePath)
                    finished successfully but the target item restored from trash not found.
                    """
                )
                return (modifiedItem, NSFileProviderError(.cannotSynchronize))
            }

            return await finaliseRestore(target: actualTarget)
        }

        return await finaliseRestore(target: target)
    }
}
