//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit
import UniformTypeIdentifiers

public extension Item {
    ///
    /// The error to report when the server refused to create an item in a folder, or to move one there.
    ///
    /// For a parent folder missing on the server the system expects "no such item" and then creates the folder again,
    /// followed by the item. The server answers 404 to a new file and 409 to a new folder or a move there, but both can
    /// have other causes, so the parent is looked up. Any other error for it would leave the item on this Mac only, for good.
    ///
    internal static func errorForRefusedPlacement(
        _ error: NKError,
        remotePath: String,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        logger: FileProviderLogger
    ) async -> Error? {
        if error.isNotFoundError || error.isConflictError, parentItemIdentifier != .rootContainer {
            let parentRemotePath = remotePath.lastIndex(of: "/").map { String(remotePath[..<$0]) } ?? remotePath
            switch await lookUpServerFile(at: parentRemotePath, account: account, remoteInterface: remoteInterface, logger: logger) {
                case .missing:
                    logger.info("The parent folder is gone from the server; the system creates it again.", [.item: parentItemIdentifier, .url: parentRemotePath])
                    return NSError.fileProviderErrorForNonExistentItem(withIdentifier: parentItemIdentifier)
                case let .failed(lookupError):
                    return lookupError
                case .folder, .found:
                    break
            }
        }

        return await error.fileProviderError(
            handlingCollisionAgainstItemInRemotePath: remotePath,
            dbManager: dbManager,
            remoteInterface: remoteInterface,
            log: logger.log
        )
    }

    ///
    /// Create a new folder on the server.
    ///
    private static func createNewFolder(
        itemTemplate: NSFileProviderItem?,
        remotePath: String,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        parentKeepDownloaded: Bool,
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        progress _: Progress,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        // A package the system sends as a plain folder. As in `createBundle`, a server folder already known under its
        // name is another item, usually the original of a copy, unless an earlier attempt of this creation made it.
        let isPackage = BundleSync.isEnabled && BundleSync.isPackageName((remotePath as NSString).lastPathComponent)
        var isNameTaken = false
        if isPackage, let itemIdentifier = itemTemplate?.itemIdentifier.rawValue {
            if let known = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: remotePath),
               !known.deleted,
               known.ocId != itemIdentifier,
               !dbManager.isOwnBundleCreate(itemIdentifier: itemIdentifier, remotePath: remotePath)
            {
                isNameTaken = true
            } else {
                dbManager.recordBundleCreate(itemIdentifier: itemIdentifier, remotePath: remotePath)
            }
        }

        // Note: when a parent folder is renamed on another client and an editor has a file open
        // inside it, the editor may recreate the old folder here, producing a server-side duplicate.
        // NSFilePresenter callbacks are only delivered when the writer uses NSFileCoordinator.
        // It is not confirmed whether the File Provider daemon already does this internally when
        // processing didUpdate renames. If it does not, wrapping rename propagation in an
        // NSFileCoordinator coordinated write would notify registered presenters.
        let (_, _, _, createError) = await remoteInterface.createFolder(
            remotePath: remotePath, account: account, options: .init(), taskHandler: { task in
                if let domain, let itemTemplate {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: itemTemplate.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        // 405: something already has this name. A folder there is used as the created one, like the classic sync
        // client merges folders. Typical cause: an earlier attempt created it but its reply got lost, so every retry
        // failed for good with "already exists" (2026-12-12).
        let usesExistingFolder = createError != .success && createError.matchesCollisionError

        if usesExistingFolder, isNameTaken {
            logger.error("The package's name is taken by an item already known on the server.", [.url: remotePath])
            return await (nil, createError.fileProviderError(
                handlingCollisionAgainstItemInRemotePath: remotePath,
                dbManager: dbManager,
                remoteInterface: remoteInterface,
                log: log
            ))
        }

        if usesExistingFolder {
            logger.info("Folder already exists on the server; using it if it is a folder.", [.url: remotePath])
        }

        guard createError == .success || usesExistingFolder else {
            logger.error(
                """
                Could not create new folder at: \(remotePath),
                    received error: \(createError.errorCode)
                    \(createError.errorDescription)
                """
            )
            return await (nil, Self.errorForRefusedPlacement(
                createError,
                remotePath: remotePath,
                parentItemIdentifier: parentItemIdentifier,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                logger: logger
            ))
        }

        // Read contents after creation
        let (_, files, _, readError) = await remoteInterface.enumerate(
            remotePath: remotePath,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: { task in
                if let domain, let itemTemplate {
                    NSFileProviderManager(for: domain)?.register(
                        task,
                        forItemWithIdentifier: itemTemplate.itemIdentifier,
                        completionHandler: { _ in }
                    )
                }
            }
        )

        guard readError == .success else {
            logger.error(
                """
                Could not read new folder at: \(remotePath),
                    received error: \(readError.errorCode)
                    \(readError.errorDescription)
                """
            )
            return await (nil, readError.fileProviderError(
                handlingCollisionAgainstItemInRemotePath: remotePath,
                dbManager: dbManager,
                remoteInterface: remoteInterface,
                log: log
            ))
        }

        guard !usesExistingFolder || files.first?.directory == true else {
            logger.error("A file, not a folder, has the name of the new folder.", [.url: remotePath])
            return await (nil, createError.fileProviderError(
                handlingCollisionAgainstItemInRemotePath: remotePath,
                dbManager: dbManager,
                remoteInterface: remoteInterface,
                log: log
            ))
        }

        guard var (directory, _, _) = await files.toSendableDirectoryMetadata(account: account, directoryToRead: remotePath) else {
            logger.error("Failed to resolve directory metadata on item conversion!")
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        guard !directory.ocId.isEmpty else {
            logger.error("Refusing to return created folder with empty ocId.", [.url: remotePath])
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        directory.downloaded = true
        directory.keepDownloaded = parentKeepDownloaded
        // A folder we just created is already fully enumerated from the framework's point of
        // view, so set `visitedDirectory` to keep future change scans covering it
        // (nextcloud/desktop#9688, #10681).
        directory.visitedDirectory = true
        if isPackage {
            dbManager.markPackageAsPlainFolder(ocId: directory.ocId)
        }
        dbManager.addItemMetadata(directory)

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: directory.contentType)

        let fpItem = await Item(
            metadata: directory,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: log
        )

        return (fpItem, nil)
    }

    private static func createNewFile(
        remotePath: String,
        localPath: String,
        itemTemplate: NSFileProviderItem,
        parentItemRemotePath: String,
        parentKeepDownloaded: Bool,
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        forcedChunkSize: Int?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        func performUpload(to uploadPath: String, headers: [String: String], uploadIdentifier: String) async -> UploadOutcome {
            let (ocId, etag, date, size, error) = await upload(
                fileLocatedAt: localPath,
                toRemotePath: uploadPath,
                usingRemoteInterface: remoteInterface,
                withAccount: account,
                inChunksSized: forcedChunkSize,
                forItemWithIdentifier: uploadIdentifier,
                dbManager: dbManager,
                creationDate: itemTemplate.creationDate as? Date,
                modificationDate: itemTemplate.contentModificationDate as? Date,
                options: NKRequestOptions(customHeader: headers, queue: .global(qos: .utility)),
                log: log,
                requestHandler: { progress.setHandlersFromAfRequest($0) },
                taskHandler: { task in
                    if let domain {
                        NSFileProviderManager(for: domain)?.register(
                            task,
                            forItemWithIdentifier: itemTemplate.itemIdentifier,
                            completionHandler: { _ in }
                        )
                    }
                },
                progressHandler: { uploadProgress in
                    // Only the byte counts: copying the whole state would also clear the file details Finder uses.
                    progress.totalUnitCount = uploadProgress.totalUnitCount
                    progress.completedUnitCount = uploadProgress.completedUnitCount
                }
            )
            return UploadOutcome(ocId: ocId, etag: etag, date: date, size: size, error: error)
        }

        // A new file must not replace one of the same name that this Mac does not know yet.
        var outcome = await performUpload(to: remotePath, headers: ["If-None-Match": "*"], uploadIdentifier: itemTemplate.itemIdentifier.rawValue)
        var fileName = itemTemplate.filename

        if outcome.error.isPreconditionFailedError {
            logger.info("Something on the server already has the name of the new file.", [.item: itemTemplate.itemIdentifier, .url: remotePath])
            switch await resolveCreateConflict(
                localFile: URL(fileURLWithPath: localPath),
                remotePath: remotePath,
                itemIdentifier: itemTemplate.itemIdentifier,
                modificationDate: itemTemplate.contentModificationDate as? Date,
                domain: domain,
                progress: progress,
                account: account,
                remoteInterface: remoteInterface,
                logger: logger,
                upload: performUpload
            ) {
                case let .success(settled):
                    outcome = settled.outcome
                    if settled.remotePath != remotePath {
                        fileName = (settled.remotePath as NSString).lastPathComponent
                    }

                case let .failure(error):
                    logger.error("Could not settle the conflict with the server's file.", [.item: itemTemplate.itemIdentifier, .url: remotePath, .error: error])
                    progress.completedUnitCount = progress.totalUnitCount
                    return (nil, error)
            }
        }

        let (ocId, etag, date, size, error) = (outcome.ocId, outcome.etag, outcome.date, outcome.size, outcome.error)
        // Also after an error or cancellation, so the system's global upload progress doesn't stay short for good.
        progress.completedUnitCount = progress.totalUnitCount

        guard error == .success, let ocId, !ocId.isEmpty else {
            logger.error(
                """
                Could not upload item with filename: \(itemTemplate.filename),
                    received error: \(error.errorCode)
                    \(error.errorDescription)
                    received ocId: \(ocId ?? "empty")
                """
            )

            // Surface the quota refusal in the main app's activity view (per-item entry +
            // per-folder summary with a "Retry all uploads" button), matching the parity
            // classic sync provides via `User::slotAddError(InsufficientRemoteStorage)` and
            // `User::slotAddErrorToGui`. See nextcloud/desktop#9598.
            if error.isGoingOverQuotaError {
                let relativePath = remotePath.replacingOccurrences(of: account.davFilesUrl, with: "")
                let fileBytes = (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? Int64) ?? itemTemplate.documentSize??.int64Value
                InsufficientQuotaReporter.reportItem(relativePath: relativePath, fileName: itemTemplate.filename, fileBytes: fileBytes, availableBytes: nil, domainIdentifier: domain?.identifier, appProxy: appProxy, log: log)
                await InsufficientQuotaReporter.reportSummary(domainIdentifier: domain?.identifier, appProxy: appProxy, log: log)
            }

            return await (nil, Self.errorForRefusedPlacement(error, remotePath: remotePath, parentItemIdentifier: itemTemplate.parentItemIdentifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, logger: logger) ?? NSFileProviderError(.cannotSynchronize))
        }

        // Re-arm the per-domain dedup so a future quota event can surface a fresh summary.
        await InsufficientQuotaReporter.clearSummaryDedup(domainIdentifier: domain?.identifier)

        logger.info(
            """
            Successfully uploaded item with identifier: \(ocId)
            filename: \(fileName)
            ocId: \(ocId)
            etag: \(etag ?? "")
            date: \(date ?? Date())
            size: \(Int(size ?? -1)),
            account: \(account.ncKitAccount)
            """
        )

        let contentType: String = if itemTemplate.contentType == .aliasFile {
            UTType.aliasFile.identifier
        } else {
            itemTemplate.contentType?.preferredMIMEType ?? ""
        }

        var newMetadata = SendableItemMetadata(
            ocId: ocId,
            account: account.ncKitAccount,
            classFile: "", // Placeholder as not set in original code
            contentType: contentType,
            // Prefer the locally-known dates the system handed us (and which we
            // just sent to the server) over the second-precision values echoed
            // back in the PUT response. Aligning these with what's on disk keeps
            // NSDocument-style editors from seeing the file as "changed by
            // another application" right after they save it.
            creationDate: (itemTemplate.creationDate as? Date) ?? date ?? Date(),
            date: (itemTemplate.contentModificationDate as? Date) ?? date ?? Date(),
            directory: false,
            e2eEncrypted: false, // Default as not set in original code
            etag: etag ?? "",
            // Without it, the item is not found in the server's trash, which lists only this number.
            fileId: TrashEntryMatching.fileId(ofOcId: ocId) ?? "",
            fileName: fileName,
            fileNameView: fileName,
            hasPreview: false, // Default as not set in original code
            iconName: "", // Placeholder as not set in original code
            mountType: "", // Placeholder as not set in original code
            ownerId: "", // Placeholder as not set in original code
            ownerDisplayName: "", // Placeholder as not set in original code
            path: "", // Placeholder as not set in original code
            serverUrl: parentItemRemotePath,
            size: size ?? 0,
            status: Status.normal.rawValue,
            downloaded: true,
            uploaded: true,
            keepDownloaded: parentKeepDownloaded,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id
        )
        newMetadata.isExecutable = itemTemplate.fileSystemFlags?.contains(.userExecutable) ?? false

        dbManager.addItemMetadata(newMetadata)

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: newMetadata.contentType)

        let fpItem = await Item(
            metadata: newMetadata,
            parentItemIdentifier: itemTemplate.parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: log
        )

        return (fpItem, nil)
    }

    ///
    /// Upload a new bundle (package) as a server folder plus manifest, see ``BundleSync``.
    ///
    private static func createBundle(
        itemTemplate: NSFileProviderItem,
        contents url: URL,
        remotePath: String,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        parentKeepDownloaded: Bool,
        domain: NSFileProviderDomain?,
        account: Account,
        remoteInterface: RemoteInterface,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        // A folder with this name on the server is usually the same bundle synced before bundle sync was turned on:
        // adopt it and send only the differences, instead of uploading everything only to find the name taken.
        let (_, existing, _, lookupError) = await remoteInterface.enumerate(remotePath: remotePath, depth: .target, showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, account: account, options: .init(), taskHandler: { _ in })
        let existsAsFolder = lookupError == .success && existing.first?.directory == true
        if lookupError == .success, !existsAsFolder {
            logger.error("A file already has the bundle's name on the server.", [.name: itemTemplate.filename])
            return await (nil, NKError(errorCode: 405, errorDescription: "").fileProviderError(
                handlingCollisionAgainstItemInRemotePath: remotePath,
                dbManager: dbManager,
                remoteInterface: remoteInterface,
                log: log
            ))
        }
        // A server folder the system already knows is another item: this bundle is usually a copy the system made of
        // it ("Library 2") and still names after it. Merging the copy in would mix two bundles, and an app presented
        // as a plain folder can't become a package anyway. Report the name as taken, so the system keeps the local
        // copy under another name. Only a retry or repeat of this very creation may find a folder it made itself.
        let itemIdentifier = itemTemplate.itemIdentifier.rawValue
        if existsAsFolder,
           let known = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: remotePath),
           !known.deleted,
           known.ocId != itemIdentifier,
           !dbManager.isOwnBundleCreate(itemIdentifier: itemIdentifier, remotePath: remotePath)
        {
            logger.error("The bundle's name is taken by an item already known on the server.", [.name: itemTemplate.filename, .item: known.ocId])
            return await (nil, NKError(errorCode: 405, errorDescription: "").fileProviderError(
                handlingCollisionAgainstItemInRemotePath: remotePath,
                dbManager: dbManager,
                remoteInterface: remoteInterface,
                log: log
            ))
        }
        if existsAsFolder {
            logger.info("Adopting the existing server folder as the bundle.", [.name: itemTemplate.filename])
        }

        dbManager.recordBundleCreate(itemIdentifier: itemIdentifier, remotePath: remotePath)

        // The bundle's file uploads count for the bundle item, so Finder shows their progress on it.
        let registerTask: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(task, forItemWithIdentifier: itemTemplate.itemIdentifier, completionHandler: { _ in })
            }
        }
        let outcome = if existsAsFolder {
            await BundleSync.adopt(bundleAt: url, to: remotePath, itemIdentifier: itemIdentifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, taskHandler: registerTask, log: log)
        } else {
            await BundleSync.Outcome(error: BundleSync.uploadNew(bundleAt: url, to: remotePath, itemIdentifier: itemIdentifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, taskHandler: registerTask, log: log))
        }
        // Also after an error or when nothing had to go up, so the system's global upload progress doesn't stay short.
        progress.completedUnitCount = progress.totalUnitCount

        guard outcome.error == .success else {
            logger.error("Could not upload bundle.", [.name: itemTemplate.filename, .error: outcome.error])
            return await (nil, Self.errorForRefusedPlacement(
                outcome.error,
                remotePath: remotePath,
                parentItemIdentifier: parentItemIdentifier,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                logger: logger
            ))
        }

        // The record stays: the system may ask again to create a bundle whose creation already completed.
        let (item, error) = await bundleItem(at: remotePath, parentItemIdentifier: parentItemIdentifier, keepDownloaded: parentKeepDownloaded, serverHasMore: outcome.serverHasMore, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log)
        if let item {
            dbManager.moveBundleBase(from: itemIdentifier, to: item.itemIdentifier.rawValue)
        }
        return (item, error)
    }

    ///
    /// Read a bundle's server folder after an upload and store it as an uploaded, downloaded item.
    ///
    /// - Parameter isConflict: The local bundle was saved as a conflict copy and has to be replaced by the server's.
    ///
    internal static func bundleItem(
        at remotePath: String,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        keepDownloaded: Bool,
        serverHasMore: Bool = false,
        isConflict: Bool = false,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)

        let (_, files, data, readError) = await remoteInterface.enumerate(remotePath: remotePath, depth: .target, showHiddenFiles: true, includeHiddenFiles: [], requestBody: BundleMark.propfindBody, account: account, options: .init(), taskHandler: { _ in })

        guard readError == .success else {
            logger.error("Could not read uploaded bundle.", [.url: remotePath, .error: readError])
            return (nil, readError.fileProviderError ?? NSFileProviderError(.cannotSynchronize))
        }

        guard var (bundle, _, _) = await files.toSendableDirectoryMetadata(account: account, directoryToRead: remotePath), !bundle.ocId.isEmpty else {
            logger.error("Could not resolve metadata of uploaded bundle.", [.url: remotePath])
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        // When the server holds files the local bundle lacks, the local copy is not the full bundle: the system is asked
        // to fetch it again (see `Item.shouldFetchContent`).
        let shouldFetchContent = serverHasMore || isConflict
        bundle.downloaded = !shouldFetchContent
        bundle.uploaded = true
        bundle.keepDownloaded = keepDownloaded
        // Until the server's version is fetched, the version must not look like it: see `conflictContentVersionSuffix`.
        bundle.fileProviderContentVersion = isConflict ? bundle.etag + conflictContentVersionSuffix : bundle.etag
        dbManager.addItemMetadata(bundle)

        // The upload marked the folder as a bundle, see `BundleMark`, and the system holds it as a package.
        if BundleMark.marks(in: data?.data ?? Data())[bundle.ocId] == true {
            dbManager.recordServerBundleHeldAsPackage(ocId: bundle.ocId)
        }

        // The system sent this app whole, so it holds it as a package and must keep seeing one.
        if BundleSync.isFolderModeAppName(bundle.fileName) {
            dbManager.markAppAsPackage(ocId: bundle.ocId)
        }

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: bundle.contentType)

        let item = await Item(
            metadata: bundle,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: log,
            shouldFetchContent: shouldFetchContent
        )

        return (item, nil)
    }

    ///
    /// A symbolic link inside an app synced in folder mode: nothing is uploaded, the link is kept in the database and
    /// written to the app's manifest a few seconds later (see ``FolderModeManifestWriter``).
    ///
    private static func createFolderModeLink(
        itemTemplate: NSFileProviderItem,
        parentItemRemotePath: String,
        parentKeepDownloaded: Bool,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        guard let target = itemTemplate.symlinkTargetPath ?? nil else {
            logger.error("A link inside an app has no target.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])
            return (nil, NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
        }

        let remotePath = parentItemRemotePath + "/" + itemTemplate.filename
        let date = (itemTemplate.contentModificationDate ?? nil) ?? Date()
        var metadata = BundleSync.linkMetadata(ocId: BundleSync.linkOcId(remotePath: remotePath), fileName: itemTemplate.filename, target: target, serverUrl: parentItemRemotePath, date: date, uploaded: false, account: account)
        metadata.symlinkTarget = target
        metadata.keepDownloaded = parentKeepDownloaded
        if let creationDate = itemTemplate.creationDate ?? nil {
            metadata.creationDate = creationDate
        }
        dbManager.addItemMetadata(metadata)
        logger.info("Keeping a link inside an app in the app's manifest.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])

        await BundleSync.noteFolderModeChange(at: remotePath, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log)

        let item = await Item(
            metadata: metadata,
            parentItemIdentifier: itemTemplate.parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: false,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: log
        )
        return (item, nil)
    }

    static func create(
        basedOn itemTemplate: NSFileProviderItem,
        fields _: NSFileProviderItemFields = NSFileProviderItemFields(),
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request _: NSFileProviderRequest = NSFileProviderRequest(),
        domain: NSFileProviderDomain? = nil,
        account: Account,
        remoteInterface: RemoteInterface,
        ignoredFiles: IgnoredFilesMatcher? = nil,
        forcedChunkSize: Int? = nil,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil,
        log: any FileProviderLogging
    ) async -> (Item?, Error?) {
        let logger = FileProviderLogger(category: "Item", log: log)
        let tempId = itemTemplate.itemIdentifier.rawValue

        // The system creates an item in the trash when one the server never had, such as an excluded package, is
        // moved there. Nothing can be uploaded into the server's trash, so it stays local instead of failing for good.
        if itemTemplate.parentItemIdentifier == .trashContainer {
            logger.info("Keeping an item created in the trash local because the server never had it.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])
            return await Item.createIgnored(basedOn: itemTemplate, parentItemRemotePath: account.trashUrl, contents: url, account: account, remoteInterface: remoteInterface, progress: progress, dbManager: dbManager, log: log)
        }

        if options.contains(.mayAlreadyExist) {
            // TODO: This needs to be properly handled with a check in the db
            logger.info(
                """
                Not creating item: \(itemTemplate.itemIdentifier.rawValue)
                as it may already exist
                """
            )
            return (nil, NSFileProviderError(.cannotSynchronize))
        }

        let parentItemIdentifier = itemTemplate.parentItemIdentifier
        var parentItemRemotePath: String
        var parentItemRelativePath: String
        // Inherit the parent's "Always keep downloaded" flag so a newly-created
        // descendant displays the same Finder overlay decoration and exposes the
        // same context-menu actions as the siblings the recursive enable in
        // `Item.set(keepDownloaded:domain:)` already pinned. Checking only the
        // immediate parent is sufficient because that recursive enable sets the
        // flag on every then-known descendant of the pinned ancestor.
        let parentKeepDownloaded: Bool

        if parentItemIdentifier == .rootContainer {
            // Mirrors the lookup `Item.rootContainer(...)` uses to merge persisted
            // per-item toggles onto the synthesised root metadata: the root
            // container can itself be pinned.
            parentKeepDownloaded = dbManager
                .itemMetadata(ocId: NSFileProviderItemIdentifier.rootContainer.rawValue)?
                .keepDownloaded ?? false
            parentItemRemotePath = account.davFilesUrl
            parentItemRelativePath = "/"
        } else {
            guard let parentItemMetadata = dbManager.directoryMetadata(
                ocId: parentItemIdentifier.rawValue
            ) else {
                logger.error(
                    """
                    Not creating item: \(itemTemplate.itemIdentifier.rawValue),
                        could not find metadata for parentItemIdentifier:
                        \(parentItemIdentifier.rawValue)
                    """
                )
                // Its row is gone once its deletion on the server was noticed. This makes the system create the folder
                // again and then the item; if the server still has the folder, that one is used.
                return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: parentItemIdentifier))
            }
            parentKeepDownloaded = parentItemMetadata.keepDownloaded
            parentItemRemotePath = parentItemMetadata.remotePath()
            parentItemRelativePath = parentItemRemotePath.replacingOccurrences(
                of: account.davFilesUrl, with: ""
            )
            // The parent can have left the account's files meanwhile, e.g. moved to the trash while items were still
            // being copied into it (trashing a folder also moves its subfolders' rows to the trash). Uploading would
            // only fill the trash; the system retries after `signalErrorResolved(.cannotSynchronize)`, sent on restore.
            guard parentItemRelativePath.starts(with: "/") else {
                logger.error("Not creating item because its parent is no longer in the files of the account.", [.item: itemTemplate.itemIdentifier, .url: parentItemRemotePath])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }
        }

        let itemTemplateIsFolder = itemTemplate.contentType?.conforms(to: .directory) ?? false
        let relativePath = parentItemRelativePath + "/" + itemTemplate.filename
        let isOnIgnoreList = ignoredFiles?.isExcluded(relativePath) ?? false

        if itemTemplate.contentType == .symbolicLink {
            // Inside an app synced in folder mode, a link is kept in the app's manifest (see BundleSync).
            if BundleSync.isEnabled, !isOnIgnoreList, BundleSync.folderModeAppRoot(of: parentItemRemotePath, account: account, dbManager: dbManager) != nil {
                return await Self.createFolderModeLink(itemTemplate: itemTemplate, parentItemRemotePath: parentItemRemotePath, parentKeepDownloaded: parentKeepDownloaded, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log)
            }
            // Excluded, the link stays on this Mac and the system stops asking to create it.
            logger.info("Excluding a symbolic link from sync because links are synced only inside apps.", [.name: itemTemplate.filename])
            return await Item.createIgnored(basedOn: itemTemplate, parentItemRemotePath: parentItemRemotePath, contents: url, account: account, remoteInterface: remoteInterface, progress: progress, dbManager: dbManager, log: log)
        }

        // The system creates an app as a plain folder, without contents, and then each item inside it. With bundle
        // sync switched on it is synced like a folder; links and executable bits go to its manifest (see BundleSync).
        let isFolderModeApp = itemTemplate.isBundleOrPackage && BundleSync.isEnabled && !isOnIgnoreList && url == nil && itemTemplateIsFolder

        // Bundles and packages (`.app`, `.key`, `.pages`, `.fcpbundle`, …) are folders that the
        // system presents as atomic files. WebDAV cannot represent the full bundle layout
        // (symlinks, resource forks, permissions); the previous recursive-mirror implementation
        // produced silently incomplete bundles or aborted mid-upload, leaving partial state on
        // the server. Until a proper transport is in place, refuse bundles at the file provider
        // boundary, route them through the existing `createIgnored` path (which returns
        // `NSFileProviderError(.excludedFromSync)`), and tell the user via the activity view.
        // Tracked at https://github.com/nextcloud/desktop/issues/9827.
        // A package on the ignore list is excluded here too, but without the warning.

        // With bundle sync switched on, a bundle is stored on the server as a folder plus a manifest (see BundleSync).
        if itemTemplate.isBundleOrPackage, BundleSync.isEnabled, !isOnIgnoreList, let url {
            return await Self.createBundle(
                itemTemplate: itemTemplate,
                contents: url,
                remotePath: parentItemRemotePath + "/" + itemTemplate.filename,
                parentItemIdentifier: parentItemIdentifier,
                parentKeepDownloaded: parentKeepDownloaded,
                domain: domain,
                account: account,
                remoteInterface: remoteInterface,
                progress: progress,
                dbManager: dbManager,
                log: log
            )
        }

        if itemTemplate.isBundleOrPackage, !isFolderModeApp {
            logger.info("Refusing to sync bundle or package because this is not supported.", [.name: itemTemplate.filename])

            if let domain, !isOnIgnoreList {
                ItemExclusionReporter.report(relativePath: relativePath, fileName: itemTemplate.filename, domainIdentifier: domain.identifier, appProxy: appProxy, log: log)
            }

            return await Item.createIgnored(basedOn: itemTemplate, parentItemRemotePath: parentItemRemotePath, contents: url, account: account, remoteInterface: remoteInterface, progress: progress, dbManager: dbManager, log: log)
        }

        guard !isLockFileName(itemTemplate.filename) || itemTemplateIsFolder else {
            return await Item.createLockFile(
                basedOn: itemTemplate,
                parentItemIdentifier: parentItemIdentifier,
                parentItemRemotePath: parentItemRemotePath,
                progress: progress,
                domain: domain,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                log: log
            )
        }

        guard !isOnIgnoreList else {
            return await Item.createIgnored(
                basedOn: itemTemplate,
                parentItemRemotePath: parentItemRemotePath,
                contents: url,
                account: account,
                remoteInterface: remoteInterface,
                progress: progress,
                dbManager: dbManager,
                log: log
            )
        }

        let fileNameLocalPath = url?.path ?? ""
        let newServerUrlFileName = parentItemRemotePath + "/" + itemTemplate.filename

        logger.debug(
            """
            About to upload item with identifier: \(tempId)
            of type: \(itemTemplate.contentType?.identifier ?? "UNKNOWN")
            (is folder: \(itemTemplateIsFolder ? "yes" : "no")
            and filename: \(itemTemplate.filename)
            to server url: \(newServerUrlFileName)
            with contents located at: \(fileNameLocalPath)
            """
        )

        guard !itemTemplateIsFolder else {
            // Bundles and packages are filtered out earlier in this function and routed through
            // `Item.createIgnored` (see the bundle-exclusion check above). Anything that still
            // arrives here as a folder is a regular directory, or an app synced in folder mode.
            return await Self.createNewFolder(
                itemTemplate: itemTemplate,
                remotePath: newServerUrlFileName,
                parentItemIdentifier: parentItemIdentifier,
                parentKeepDownloaded: parentKeepDownloaded,
                domain: domain,
                account: account,
                remoteInterface: remoteInterface,
                progress: progress,
                dbManager: dbManager,
                log: log
            )
        }

        let created = await Self.createNewFile(
            remotePath: newServerUrlFileName,
            localPath: fileNameLocalPath,
            itemTemplate: itemTemplate,
            parentItemRemotePath: parentItemRemotePath,
            parentKeepDownloaded: parentKeepDownloaded,
            domain: domain,
            account: account,
            remoteInterface: remoteInterface,
            forcedChunkSize: forcedChunkSize,
            progress: progress,
            dbManager: dbManager,
            appProxy: appProxy,
            log: log
        )

        if created.1 == nil {
            await BundleSync.noteFolderModeChange(at: newServerUrlFileName, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log)
        }

        return created
    }
}
