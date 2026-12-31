//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudFileProviderXPC
import NextcloudKit
import os

public extension Item {
    private enum RemoteDeletionResult {
        case success
        case retryableServerFailure
        case retryableAuthenticationFailure
        case permanentFailure
    }

    private func deleteRemoteItem(
        domain: NSFileProviderDomain?,
        dbManager: FilesDatabaseManager
    ) async -> RemoteDeletionResult {
        let remotePath = metadata.remotePath()
        let chunkUploadOwnerIdentifiersToDiscard = chunkUploadItemIdentifiersToDiscard(dbManager: dbManager)
        let (_, _, error) = await remoteInterface.delete(
            remotePath: remotePath,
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

        guard error == .success || error.isNotFoundError else {
            logger.error("Could not delete the remote item for an excluded destination.", [.item: itemIdentifier, .url: remotePath, .error: error])

            if error == .urlError || error.isCouldntConnectError {
                return .retryableServerFailure
            }

            if error.isUnauthenticatedError || error.isUnauthorizedError {
                return .retryableAuthenticationFailure
            }

            // Server-side permission and policy failures are not made recoverable by retrying.
            // Keep the exclusion marker so the provider's follow-up delete remains local-only.
            return .permanentFailure
        }

        logger.info("Deleted the remote item for an excluded destination.", [.item: itemIdentifier, .url: remotePath])
        discardChunkUploads(
            forItemIdentifiers: chunkUploadOwnerIdentifiersToDiscard,
            usingRemoteInterface: remoteInterface,
            dbManager: dbManager,
            logger: logger
        )
        return .success
    }

    /// - Parameter hasNewContents: Whether the contents are uploaded to the new place next. The item then counts as moved
    ///   also when it was deleted on the server, as an edit wins over a deletion.
    func move(
        newFileName: String,
        newParentItemIdentifier: NSFileProviderItemIdentifier,
        newParentItemRemotePath: String,
        hasNewContents: Bool = false,
        domain: NSFileProviderDomain? = nil,
        progress: Progress,
        dbManager: FilesDatabaseManager
    ) async -> (Item?, Error?) {
        let ocId = itemIdentifier.rawValue
        let oldRemotePath = metadata.serverUrl + "/" + filename
        let newRemotePath = newParentItemRemotePath + "/" + newFileName
        let registerTask: @Sendable (URLSessionTask) -> Void = { task in
            if let domain {
                NSFileProviderManager(for: domain)?.register(
                    task,
                    forItemWithIdentifier: self.itemIdentifier,
                    completionHandler: { _ in }
                )
            }
        }
        // A document we hold a token lock on (e.g. open in Excel/Word, which made a "~$" lock
        // file) can only be moved with that token; without it the server answers 423 Locked and
        // renaming from the app's title bar fails. Directories never carry our token lock.
        var moveHeaders = [String: String]()
        if !contentType.conforms(to: .directory), let token = metadata.lockToken {
            let lockToken = token.hasPrefix("opaquelocktoken:") ? token : "opaquelocktoken:\(token)"
            moveHeaders["If"] = "<\(oldRemotePath.urlEncoded ?? oldRemotePath)> (<\(lockToken)>)"
        }
        // Until the database has the new location, a working-set scan must not take the item for deleted.
        let moveToken = dbManager.itemMoveActivity.begin(sourcePath: oldRemotePath)
        defer { dbManager.itemMoveActivity.finish(moveToken) }

        let (_, _, moveError) = await remoteInterface.move(
            remotePathSource: oldRemotePath,
            remotePathDestination: newRemotePath,
            overwrite: false,
            account: account,
            options: NKRequestOptions(customHeader: moveHeaders),
            taskHandler: registerTask
        )

        func renameStoredItem() -> SendableItemMetadata? {
            if contentType.conforms(to: .directory) {
                _ = dbManager.renameDirectoryAndPropagateToChildren(
                    ocId: ocId,
                    newServerUrl: newParentItemRemotePath,
                    newFileName: newFileName
                )
            } else {
                dbManager.renameItemMetadata(
                    ocId: ocId,
                    newServerUrl: newParentItemRemotePath,
                    newFileName: newFileName
                )
            }
            return dbManager.itemMetadata(ocId: ocId)
        }

        let newMetadata: SendableItemMetadata
        if moveError.isPreconditionFailedError || (hasNewContents && moveError.isNotFoundError) {
            logger.info(
                "Checking the move after the server refused it.",
                [.item: itemIdentifier, .url: newRemotePath, .error: moveError]
            )
            do {
                newMetadata = try await withTaskCancellationHandler {
                    try await recoverMove(
                        from: oldRemotePath,
                        to: newRemotePath,
                        newFileName: newFileName,
                        newParentItemRemotePath: newParentItemRemotePath,
                        registerTask: registerTask,
                        progress: progress,
                        dbManager: dbManager
                    )
                } onCancel: {
                    progress.cancel()
                }
                logger.info("Reconciled the completed move.", [.item: itemIdentifier, .url: newRemotePath])
            } catch {
                guard hasNewContents, (error as? NSFileProviderError)?.code == .cannotSynchronize else {
                    return (nil, error)
                }
                if let recoveryError = await prepareUploadAfterRefusedMove(moveError, from: oldRemotePath, to: newRemotePath, domain: domain, dbManager: dbManager) {
                    logger.error("Could not move the edited item.", [.item: itemIdentifier, .url: newRemotePath, .error: recoveryError])
                    return (nil, recoveryError)
                }
                guard let storedMetadata = renameStoredItem() else {
                    logger.error("Could not acquire the edited item's metadata.", [.item: itemIdentifier])
                    return (nil, NSFileProviderError(.cannotSynchronize))
                }
                newMetadata = storedMetadata
            }
        } else {
            guard moveError == .success else {
                logger.error(
                    "Could not move the item.",
                    [.item: itemIdentifier, .url: newRemotePath, .error: moveError]
                )
                if newParentItemIdentifier != parentItemIdentifier {
                    return await (nil, Self.errorForRefusedPlacement(
                        moveError,
                        remotePath: newRemotePath,
                        parentItemIdentifier: newParentItemIdentifier,
                        account: account,
                        remoteInterface: remoteInterface,
                        dbManager: dbManager,
                        logger: logger
                    ))
                }
                return await (nil, moveError.fileProviderError(
                    handlingCollisionAgainstItemInRemotePath: newRemotePath,
                    dbManager: dbManager,
                    remoteInterface: remoteInterface,
                    log: logger.log
                ))
            }

            guard let storedMetadata = renameStoredItem() else {
                logger.error("Could not acquire the moved item's metadata.", [.item: itemIdentifier])
                return (
                    nil,
                    NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)
                )
            }
            newMetadata = storedMetadata
        }

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: newMetadata.contentType)

        let modifiedItem = await Item(
            metadata: newMetadata,
            parentItemIdentifier: newParentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log
        )
        return (modifiedItem, nil)
    }

    private func recoverMove(
        from sourcePath: String,
        to destinationPath: String,
        newFileName: String,
        newParentItemRemotePath: String,
        registerTask: @Sendable @escaping (URLSessionTask) -> Void,
        progress: Progress,
        dbManager: FilesDatabaseManager
    ) async throws -> SendableItemMetadata {
        func checkCancellation() throws {
            if progress.isCancelled || Task.isCancelled {
                throw CocoaError(.userCancelled)
            }
        }

        func identifier(at remotePath: String) async throws -> String? {
            try checkCancellation()
            let activeTask = OSAllocatedUnfairLock<URLSessionTask?>(initialState: nil)
            progress.cancellationHandler = { activeTask.withLock { $0 }?.cancel() }
            defer { progress.cancellationHandler = nil }
            let (_, files, _, error) = await remoteInterface.enumerate(
                remotePath: remotePath,
                depth: .target,
                showHiddenFiles: true,
                includeHiddenFiles: [],
                requestBody: nil,
                account: account,
                options: .init(),
                taskHandler: { task in
                    activeTask.withLock { $0 = task }
                    if progress.isCancelled {
                        task.cancel()
                    }
                    registerTask(task)
                }
            )
            try checkCancellation()
            if error.errorCode == NSURLErrorCancelled {
                throw CocoaError(.userCancelled)
            }
            if error.isNotFoundError {
                return nil
            }
            guard error == .success else {
                logger.error("Could not look up the move path.", [.item: itemIdentifier, .url: remotePath, .error: error])
                // A failed PROPFIND provides no evidence of a filename collision.
                if let lookupError = error.fileProviderError, [.serverUnreachable, .notAuthenticated].contains(lookupError.code) {
                    throw lookupError
                }
                throw NSFileProviderError(.cannotSynchronize)
            }
            guard files.count == 1,
                  let file = files.first,
                  file.fullUrlMatches(remotePath)
            else {
                logger.error("The move path lookup did not return exactly the requested item.", [.item: itemIdentifier, .url: remotePath])
                throw NSFileProviderError(.cannotSynchronize)
            }

            let ocId = file.ocId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ocId.isEmpty else {
                logger.error("The move path lookup returned an empty item identifier.", [.item: itemIdentifier, .url: remotePath])
                throw NSFileProviderError(.cannotSynchronize)
            }
            return ocId
        }

        guard let destinationId = try await identifier(at: destinationPath) else {
            logger.error("The move destination was missing during recovery.", [.item: itemIdentifier, .url: destinationPath])
            throw NSFileProviderError(.cannotSynchronize)
        }
        let sourceId = try await identifier(at: sourcePath)
        let ocId = itemIdentifier.rawValue

        if sourceId == ocId, destinationId != ocId {
            logger.info("Confirmed the move destination is occupied by another item.", [.item: itemIdentifier, .url: destinationPath])
            // The system can only resolve a collision when it knows with which item, for example when two names are
            // swapped. Only an item the server just confirmed there is named: a cached one may be out of date.
            if let occupant = dbManager.itemMetadata(ocId: destinationId), !occupant.deleted, occupant.hasSameRemotePath(as: destinationPath),
               let occupyingItem = await Item.storedItem(
                   identifier: .init(destinationId), account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: logger.log
               )
            {
                throw NSError.fileProviderErrorForCollision(with: occupyingItem)
            }
            throw NSFileProviderError(.filenameCollision)
        }
        // A shared item can have the same identifier at both locations.
        guard destinationId == ocId, sourceId != ocId else {
            logger.error("The server paths did not confirm a completed move.", [.item: itemIdentifier, .url: destinationPath])
            throw NSFileProviderError(.cannotSynchronize)
        }

        do {
            return try dbManager.reconcileCompletedMove(
                ocId: ocId,
                sourcePath: sourcePath,
                newServerUrl: newParentItemRemotePath,
                newFileName: newFileName,
                isCancelled: { progress.isCancelled || Task.isCancelled }
            )
        } catch is CancellationError {
            throw CocoaError(.userCancelled)
        } catch {
            logger.error("Could not reconcile the completed move.", [.item: itemIdentifier, .url: destinationPath, .error: error])
            throw NSFileProviderError(.cannotSynchronize)
        }
    }

    /// The content version a change is based on, `nil` if the system does not know one.
    private static func contentVersion(of baseVersion: NSFileProviderItemVersion) -> String? {
        guard baseVersion.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent,
              let version = String(data: baseVersion.contentVersion, encoding: .utf8),
              !version.isEmpty
        else {
            return nil
        }
        return version
    }

    private func modifyContents(
        contents newContents: URL?,
        remotePath: String,
        newCreationDate: Date?,
        newContentModificationDate: Date?,
        baseVersion: NSFileProviderItemVersion,
        options: NSFileProviderModifyItemOptions,
        forcedChunkSize: Int?,
        domain: NSFileProviderDomain?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil
    ) async -> (Item?, Error?) {
        let ocId = itemIdentifier.rawValue

        guard let newContents else {
            logger.error("Cannot upload modified content because a nil URL was provided.", [.item: itemIdentifier])
            return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
        }

        guard var metadata = dbManager.itemMetadata(ocId: ocId) else {
            logger.error("Could not acquire metadata of item.", [.item: itemIdentifier])
            return (
                nil,
                NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)
            )
        }

        guard let updatedMetadata = dbManager.setStatusForItemMetadata(metadata, status: .uploading) else {
            logger.info("Could not acquire updated metadata of item. Unable to update item status to uploading.", [.item: itemIdentifier])
            return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
        }
        metadata = updatedMetadata

        var lockHeaders = [String: String]()
        if let token = metadata.lockToken {
            // Percent-encode the tagged URL: HTTP header values must be ASCII, and a raw
            // non-ASCII path (e.g. "Nákup") stops the server from seeing the token, so
            // our own lock rejects the upload with 423. Same as upstream master.
            let lockToken = token.hasPrefix("opaquelocktoken:") ? token : "opaquelocktoken:\(token)"
            lockHeaders["If"] = "<\(remotePath.urlEncoded ?? remotePath)> (<\(lockToken)>)"
        }

        // Without a precondition the PUT silently overwrites a server copy that changed since the edited version was
        // synced. `If-Match` makes the server refuse such an upload with 412.
        //
        // The edit is based on `baseVersion`, whose content version is the one of `Item.itemVersion`. If that is still
        // the version we present, the server should have the row's etag: it can be newer than the content version, as
        // locking changes the etag only. Otherwise the row already describes a newer server version than the one that
        // was edited, and the server has to refuse the upload.
        let presentedVersion = metadata.fileProviderContentVersion ?? metadata.etag
        let baseContentVersion = Self.contentVersion(of: baseVersion)
        let editsPresentedVersion = baseContentVersion == nil || baseContentVersion == presentedVersion
        let expectedEtag = editsPresentedVersion ? metadata.etag : (baseContentVersion ?? "")

        // The edited content was already saved as a conflict copy and not yet replaced by the server's version.
        let isKnownConflict = (baseContentVersion ?? presentedVersion).hasSuffix(conflictContentVersionSuffix)

        // The system passes `.failOnConflict` (macOS 26+) only for apps that handle conflicts themselves. It then
        // expects `.localVersionConflictingWithServer`. Every other conflict is settled in `resolveUploadConflict`.
        var nativeFailOnConflict = false
        if #available(macOS 26.0, *) {
            nativeFailOnConflict = options.contains(.failOnConflict)
        }

        // The files of an app belong together: keeping the server's version of some of them would break the code
        // signature, so there the last writer still wins. In any other package synced as a folder both versions are
        // kept, with the copy next to the package, as an additional file does not belong into it.
        let folderModeRoot = BundleSync.folderModeAppRoot(of: remotePath, account: account, dbManager: dbManager) as NSString?
        let isInsideFolderModeApp = folderModeRoot.map { BundleSync.isFolderModeAppName($0.lastPathComponent) } ?? false
        let conflictCopyBasePath = folderModeRoot.map { "\($0) - \((remotePath as NSString).lastPathComponent)" }

        // A lock token keeps others from writing from now on, but says nothing about a change made on the server before
        // the file was locked, so the etag is sent with it. Locking changes the etag too; `createLockFile` stores the
        // new one only if the content is still the one we know.
        var headers = lockHeaders
        let sentIfMatch = (nativeFailOnConflict || !isInsideFolderModeApp)
            && !expectedEtag.isEmpty && !isKnownConflict
        if sentIfMatch {
            // Our stored etag is normalized (unquoted); Sabre/DAV compares If-Match
            // against the quoted resource ETag, so re-add the quotes.
            headers["If-Match"] = "\"\(expectedEtag)\""
        }

        func performUpload(to uploadPath: String, headers: [String: String], uploadIdentifier: String) async -> UploadOutcome {
            let (_, etag, date, size, error) = await upload(
                fileLocatedAt: newContents.path,
                toRemotePath: uploadPath,
                usingRemoteInterface: remoteInterface,
                withAccount: account,
                inChunksSized: forcedChunkSize,
                forItemWithIdentifier: uploadIdentifier,
                dbManager: dbManager,
                creationDate: newCreationDate,
                modificationDate: newContentModificationDate,
                options: NKRequestOptions(customHeader: headers, queue: .global(qos: .utility)),
                log: logger.log,
                requestHandler: { progress.setHandlersFromAfRequest($0) },
                taskHandler: { task in
                    if let domain {
                        NSFileProviderManager(for: domain)?.register(
                            task,
                            forItemWithIdentifier: self.itemIdentifier,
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
            return UploadOutcome(etag: etag, date: date, size: size, error: error)
        }

        /// Record a failure the system tries again later.
        func retryLater(_ error: Error) -> (Item?, Error?) {
            progress.completedUnitCount = progress.totalUnitCount
            if let current = dbManager.itemMetadata(ocId: ocId) {
                metadata.chunkUploadId = current.chunkUploadId
                // A scan may have learned a new location during the upload.
                metadata.serverUrl = current.serverUrl
                metadata.fileName = current.fileName
            }
            metadata.status = Status.uploadError.rawValue
            metadata.sessionError = error.localizedDescription
            dbManager.addItemMetadata(metadata)
            Self.signalWorkingSet(domain: domain)
            return (nil, error)
        }

        var outcome = isKnownConflict
            ? UploadOutcome(error: NKError(statusCode: 412, fallbackDescription: "The file changed on the server."))
            : await performUpload(to: remotePath, headers: headers, uploadIdentifier: ocId)

        // With a lock token the 412 can also mean that the token is stale, so look closer even for apps that handle
        // conflicts themselves.
        var isConflict = (sentIfMatch || isKnownConflict) && outcome.error.isPreconditionFailedError
        if isConflict, !nativeFailOnConflict || metadata.lockToken != nil {
            logger.info("The file on the server is not the version that was edited.", [.item: itemIdentifier, .name: filename])
            let resolution = await resolveUploadConflict(
                localFile: newContents,
                remotePath: remotePath,
                metadata: metadata,
                editsPresentedVersion: editsPresentedVersion && !isKnownConflict,
                lockHeaders: lockHeaders,
                savesCopy: !nativeFailOnConflict,
                copyBasePath: conflictCopyBasePath,
                modificationDate: newContentModificationDate,
                domain: domain,
                progress: progress,
                dbManager: dbManager,
                upload: performUpload
            )
            switch resolution {
                case let .uploaded(newOutcome):
                    outcome = newOutcome
                    isConflict = false

                case .conflict:
                    break

                case let .savedAsCopy(item):
                    progress.completedUnitCount = progress.totalUnitCount
                    await LockedUploadRetry.shared.uploadSucceeded(ocId: ocId)
                    return (item, nil)

                case let .failed(error):
                    logger.error("Could not settle the conflict with the server's version.", [.item: itemIdentifier, .name: filename, .error: error])
                    return retryLater(error)
            }
        }

        if outcome.error.isNotFoundError || outcome.error.isConflictError {
            switch await prepareUploadAfterDeletion(to: remotePath, dbManager: dbManager) {
                case .ready:
                    // The precondition keeps a file that appears there meanwhile.
                    outcome = await performUpload(to: remotePath, headers: ["If-None-Match": "*"], uploadIdentifier: ocId)
                    if outcome.error.isPreconditionFailedError {
                        return retryLater(Self.retryableConflictError("Upload rejected: the file appeared on the server again."))
                    }
                    if outcome.error == .success {
                        // The folders created again have new identifiers.
                        Self.signalWorkingSet(domain: domain)
                    }

                case .notDeleted:
                    break

                case .moved:
                    // The lock token belongs to the old path.
                    metadata.lockToken = nil
                    return retryLater(Self.movedOnServerError)

                case let .failed(error):
                    logger.error("Could not restore the deleted folder of the edited file.", [.item: itemIdentifier, .name: filename, .error: error])
                    return retryLater(error)
            }
        }

        let (etag, date, size, error) = (outcome.etag, outcome.date, outcome.size, outcome.error)
        // Also after an error or cancellation, so the system's global upload progress doesn't stay short for good.
        progress.completedUnitCount = progress.totalUnitCount

        // `metadata` is a value snapshot captured before `upload()`. A partial chunked-upload
        // failure leaves the current resumable upload identifier in Realm, but the error paths
        // below write this snapshot back. Refresh the identifier so that write does not replace the
        // current identifier with its pre-upload value. Successful and non-resumable uploads clear it.
        metadata.chunkUploadId = dbManager.itemMetadata(ocId: ocId)?.chunkUploadId

        guard error == .success else {
            logger.error(
                """
                Could not upload item \(ocId)
                with filename: \(filename),
                received error: \(error.errorCode),
                \(error.errorDescription)
                """
            )

            // The app asked to handle conflicts itself. Do not commit the rejected upload; re-enumerate so the
            // server's newer version is fetched.
            if nativeFailOnConflict, isConflict, #available(macOS 26.0, *) {
                logger.error("Upload rejected: the file changed on the server since the last sync.", [.item: itemIdentifier, .name: filename])
                metadata.lockToken = nil
                metadata.status = Status.uploadError.rawValue
                metadata.sessionError = error.errorDescription
                dbManager.addItemMetadata(metadata)
                Self.signalWorkingSet(domain: domain)
                return (nil, NSFileProviderError(.localVersionConflictingWithServer))
            }

            if error.isLockedError {
                await LockedUploadRetry.shared.uploadWasRefused(ocId: ocId)
            }

            if error.isPreconditionFailedError || error.isLockedError {
                logger.info("Clearing stale lock token after lock/precondition error.", [.item: itemIdentifier])
                metadata.lockToken = nil
                // Signal re-enumeration: if the parent was also renamed (causing the
                // precondition failure), the working set check will update the path
                // before the system retries.
                if let domain, let manager = NSFileProviderManager(for: domain) {
                    Task {
                        try? await manager.signalEnumerator(for: .workingSet)
                    }
                }
            }

            // The server refuses the path although the file is there. Clear any stale lock
            // token and signal the working set enumerator. Return cannotSynchronize rather
            // than noSuchItem, for which the system would delete the edited file.
            if error.isNotFoundError {
                metadata.lockToken = nil
                metadata.status = Status.uploadError.rawValue
                metadata.sessionError = error.errorDescription
                dbManager.addItemMetadata(metadata)
                if let domain, let manager = NSFileProviderManager(for: domain) {
                    Task {
                        try? await manager.signalEnumerator(for: .workingSet)
                    }
                }
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            metadata.status = Status.uploadError.rawValue
            metadata.sessionError = error.errorDescription
            dbManager.addItemMetadata(metadata)

            // Surface the quota refusal in the main app's activity view (per-item entry +
            // per-folder summary with a "Retry all uploads" button), matching the parity
            // classic sync provides via `User::slotAddError(InsufficientRemoteStorage)` and
            // `User::slotAddErrorToGui`. See nextcloud/desktop#9598.
            if error.isGoingOverQuotaError {
                let relativePath = remotePath.replacingOccurrences(of: account.davFilesUrl, with: "")
                let fileBytes = (try? FileManager.default.attributesOfItem(atPath: newContents.path)[.size] as? Int64) ?? documentSize?.int64Value
                InsufficientQuotaReporter.reportItem(relativePath: relativePath, fileName: filename, fileBytes: fileBytes, availableBytes: nil, domainIdentifier: domain?.identifier, appProxy: appProxy, log: logger.log)
                await InsufficientQuotaReporter.reportSummary(domainIdentifier: domain?.identifier, appProxy: appProxy, log: logger.log)
            }

            // Moving should be done before uploading and should catch collisions already, but,
            // it is painless to check here too just in case
            return await (nil, error.fileProviderError(handlingCollisionAgainstItemInRemotePath: remotePath, dbManager: dbManager, remoteInterface: remoteInterface, log: logger.log))
        }

        // Re-arm the per-domain dedup so a future quota event can surface a fresh summary.
        await InsufficientQuotaReporter.clearSummaryDedup(domainIdentifier: domain?.identifier)
        await LockedUploadRetry.shared.uploadSucceeded(ocId: ocId)

        logger.info(
            """
            Successfully uploaded item with identifier: \(ocId)
            and filename: \(filename)
            """
        )

        // Set the status in memory only: the single write below persists it together with the
        // upload result (each Realm commit is costly on a large database).
        var newMetadata =
            dbManager.itemMetadata(ocId: updatedMetadata.ocId) ?? SendableItemMetadata(value: updatedMetadata)
        newMetadata.status = Status.normal.rawValue

        // Prefer the mtime we just handed to the server (and which is on disk)
        // over the truncated, second-precision value the PUT response carries
        // in `Last-Modified`. Aligning `metadata.date` with what's on disk keeps
        // NSDocument-style editors (Xcode, TextEdit, …) from seeing the file as
        // "changed by another application" right after they save it.
        newMetadata.date = newContentModificationDate ?? date ?? metadata.date
        newMetadata.etag = etag ?? metadata.etag
        newMetadata.fileProviderContentVersion = newMetadata.etag
        newMetadata.ocId = ocId
        newMetadata.size = size ?? 0
        newMetadata.session = ""
        newMetadata.sessionError = ""
        newMetadata.sessionTaskIdentifier = 0
        newMetadata.downloaded = true
        newMetadata.uploaded = true
        newMetadata.chunkUploadId = metadata.chunkUploadId

        dbManager.addItemMetadata(newMetadata)

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: newMetadata.contentType)

        let modifiedItem = await Item(
            metadata: newMetadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log
        )

        return (modifiedItem, nil)
    }

    func modify(
        itemTarget: NSFileProviderItem,
        baseVersion: NSFileProviderItemVersion = NSFileProviderItemVersion(),
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest = NSFileProviderRequest(),
        ignoredFiles: IgnoredFilesMatcher? = nil,
        domain: NSFileProviderDomain? = nil,
        forcedChunkSize: Int? = nil,
        progress: Progress = .init(),
        dbManager: FilesDatabaseManager,
        appProxy: (any AppProtocol)? = nil,
        exclusionMarkerWriter: (@Sendable (String) -> Bool)? = nil
    ) async -> (Item?, Error?) {
        // For your own good: don't use "self" below here, it'll save you pain debugging when you do
        // refactors later on. Just use modifiedItem
        var modifiedItem = self

        if isFolderModeLink {
            return await modifyFolderModeLink(itemTarget: itemTarget, changedFields: changedFields, dbManager: dbManager)
        }

        // Bundle/package modifications never reach the server in this build (see Item.create).
        // We still see them on this code path for items that are already on disk locally — e.g.
        // a previously-synced bundle that the user just edited. Refuse the modification, route
        // through `modifyUnuploaded` (which returns `NSFileProviderError(.excludedFromSync)`),
        // and surface the situation in the activity view.
        // Tracked at https://github.com/nextcloud/desktop/issues/9827.
        // A package on the ignore list that keeps its name and folder is excluded here too, but without the warning, because a rename or move may take it off the list.

        let sourceRelativePath = account.filesRootRelativePath(for: modifiedItem.metadata.remotePath())
        let sourceIsExcluded = sourceRelativePath.map { ignoredFiles?.isExcluded($0) ?? false } ?? false

        // Moving a package that exists on the server to the trash only trashes it there; no contents are sent (the
        // trash path below returns for folders before any upload). Refusing it left the item on the server and the
        // move failing for good, with a bogus "not synchronized" warning (2026-12-12, Keka `.kextraction` leftovers).
        let isTrashingPackageOnServer = isBundleOrPackage
            && changedFields.contains(.parentItemIdentifier)
            && itemTarget.parentItemIdentifier == .trashContainer
            && !changedFields.contains(.contents)
            && (isUploaded || !metadata.etag.isEmpty)

        // With bundle sync switched on, a bundle is handled like a folder (rename, move, trash) and its changed
        // contents are sent with BundleSync below. A bundle on the ignore list stays excluded.
        let syncsBundle = isBundleOrPackage && BundleSync.isEnabled && !sourceIsExcluded

        if isBundleOrPackage, !isTrashingPackageOnServer, !syncsBundle {
            logger.info("Refusing to sync modification of bundle/package — feature not supported.", [.name: filename])

            let staysExcluded = sourceIsExcluded && changedFields.isDisjoint(with: [.filename, .parentItemIdentifier])

            if let domain, !staysExcluded {
                let relativePath = (metadata.serverUrl + "/" + metadata.fileName).replacingOccurrences(of: account.davFilesUrl, with: "")
                ItemExclusionReporter.report(relativePath: relativePath, fileName: filename, domainIdentifier: domain.identifier, appProxy: appProxy, log: logger.log)
            }

            guard let modifiedIgnored = await modifyUnuploaded(itemTarget: itemTarget, baseVersion: baseVersion, changedFields: changedFields, contents: newContents, options: options, request: request, ignoredFiles: ignoredFiles, domain: domain, forcedChunkSize: forcedChunkSize, progress: progress, dbManager: dbManager) else {
                logger.error("Unable to mark bundle as excluded.", [.name: filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            guard exclusionMarkerWriter?(metadata.ocId) ?? dbManager.markItemAsExcludedFromSync(ocId: metadata.ocId) else {
                logger.error("Unable to persist bundle exclusion state.", [.item: itemIdentifier, .name: filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            return (modifiedIgnored, NSFileProviderError(.excludedFromSync))
        }

        guard metadata.classFile != "lock", !isLockFileName(metadata.fileName) else {
            return await modifiedItem.modifyLockFile(
                itemTarget: itemTarget,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                forcedChunkSize: forcedChunkSize,
                progress: progress,
                dbManager: dbManager
            )
        }

        guard !sourceIsExcluded || isTrashingPackageOnServer else {
            logger.info("File is in the ignore list. Any follow-up provider deletion will have no remote effect.", [.item: modifiedItem.itemIdentifier, .name: modifiedItem.filename])

            guard let modifiedIgnored = await modifyUnuploaded(
                itemTarget: itemTarget,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                forcedChunkSize: forcedChunkSize,
                progress: progress,
                dbManager: dbManager
            ) else {
                logger.error("Unable to modify ignored file.", [.item: modifiedItem.itemIdentifier, .name: modifiedItem.filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            return (modifiedIgnored, NSFileProviderError(.excludedFromSync))
        }

        guard itemTarget.itemIdentifier == modifiedItem.itemIdentifier else {
            logger.error("Could not modify item, different identifier to the item the modification was targeting (\(itemTarget.itemIdentifier.rawValue)).", [.item: modifiedItem])

            return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
        }

        let newParentItemIdentifier = itemTarget.parentItemIdentifier
        let isFolder = modifiedItem.contentType.conforms(to: .directory)
        // Bundles/packages were short-circuited at the top of this function, so anything that
        // makes it this far as a folder is a regular directory.

        if options.contains(.mayAlreadyExist) {
            // TODO: This needs to be properly handled with a check in the db
            logger.info("Modification for item may already exist.", [.item: modifiedItem])
        }

        var newParentItemRemoteUrl: String

        // The target parent should already be present in our database. The system will have synced
        // remote changes and then, upon user interaction, will try to modify the item.
        // That is, if the parent item has changed at all (it might not have)
        if newParentItemIdentifier == .rootContainer {
            newParentItemRemoteUrl = account.davFilesUrl
        } else if newParentItemIdentifier == .trashContainer {
            newParentItemRemoteUrl = account.trashUrl
        } else {
            guard let parentItemMetadata = dbManager.directoryMetadata(ocId: newParentItemIdentifier.rawValue) else {
                logger.error("Not modifying item, could not find metadata for target parentItemIdentifier \"\(newParentItemIdentifier.rawValue)\"!", [.item: modifiedItem])
                return (
                    nil,
                    NSError.fileProviderErrorForNonExistentItem(withIdentifier: newParentItemIdentifier)
                )
            }

            newParentItemRemoteUrl = parentItemMetadata.serverUrl + "/" + parentItemMetadata.fileName
        }

        let newServerUrlFileName = newParentItemRemoteUrl + "/" + itemTarget.filename
        let destinationRelativePath = account.filesRootRelativePath(for: newServerUrlFileName)
        let destinationIsExcluded = destinationRelativePath.map { ignoredFiles?.isExcluded($0) ?? false } ?? false

        logger.debug("About to modify item.", [.item: modifiedItem])

        if destinationIsExcluded {
            logger.info("Destination is excluded from sync.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])

            guard let modifiedIgnored = await modifyUnuploaded(
                itemTarget: itemTarget,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                forcedChunkSize: forcedChunkSize,
                progress: progress,
                dbManager: dbManager
            ) else {
                logger.error("Unable to modify item with an excluded destination.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            // The provider will call deleteItem after receiving .excludedFromSync. Persist this
            // intent before deleting remotely so a successful remote delete cannot be followed by
            // an unrecognised local deletion if the database write fails.
            guard exclusionMarkerWriter?(modifiedItem.metadata.ocId) ?? dbManager.markItemAsExcludedFromSync(ocId: modifiedItem.metadata.ocId) else {
                logger.error("Unable to persist exclusion state for an excluded destination.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            let hasRemoteCounterpart = modifiedItem.isUploaded || !modifiedItem.metadata.etag.isEmpty
            if hasRemoteCounterpart, !modifiedItem.metadata.isTrashed {
                switch await modifiedItem.deleteRemoteItem(domain: domain, dbManager: dbManager) {
                    case .success:
                        if let domain, let destinationRelativePath {
                            ItemExclusionReporter.report(
                                relativePath: destinationRelativePath,
                                fileName: itemTarget.filename,
                                reason: .excludedDestination,
                                domainIdentifier: domain.identifier,
                                appProxy: appProxy,
                                log: logger.log
                            )
                        }

                        return (modifiedIgnored, NSFileProviderError(.excludedFromSync))
                    case .retryableServerFailure:
                        if !dbManager.removeExcludedFromSyncMarker(ocId: modifiedItem.metadata.ocId) {
                            logger.error("Unable to roll back exclusion state after remote deletion failed.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                        }

                        return (nil, NSFileProviderError(.serverUnreachable))
                    case .retryableAuthenticationFailure:
                        if !dbManager.removeExcludedFromSyncMarker(ocId: modifiedItem.metadata.ocId) {
                            logger.error("Unable to roll back exclusion state after remote deletion failed.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                        }

                        return (nil, NSFileProviderError(.notAuthenticated))
                    case .permanentFailure:
                        logger.error("Retaining exclusion state after a permanent remote deletion failure.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                        if let domain, let destinationRelativePath {
                            ItemExclusionReporter.report(
                                relativePath: destinationRelativePath,
                                fileName: itemTarget.filename,
                                reason: .remoteDeletionFailed,
                                domainIdentifier: domain.identifier,
                                appProxy: appProxy,
                                log: logger.log
                            )
                        }
                        return (modifiedIgnored, NSFileProviderError(.excludedFromSync))
                }
            }

            if let domain, let destinationRelativePath {
                ItemExclusionReporter.report(
                    relativePath: destinationRelativePath,
                    fileName: itemTarget.filename,
                    reason: .excludedDestination,
                    domainIdentifier: domain.identifier,
                    appProxy: appProxy,
                    log: logger.log
                )
            }

            return (modifiedIgnored, NSFileProviderError(.excludedFromSync))
        }

        // We are handling an item that is available locally but not on the server -- so create it
        // This can happen when a previously ignored file is no longer ignored
        if !modifiedItem.isUploaded, modifiedItem.isDownloaded, modifiedItem.metadata.etag == "" {
            return await modifiedItem.createUnuploaded(
                itemTarget: itemTarget,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                forcedChunkSize: forcedChunkSize,
                progress: progress,
                dbManager: dbManager
            )
        }

        if changedFields.contains(.parentItemIdentifier)
            && newParentItemIdentifier == .trashContainer
            && modifiedItem.metadata.isTrashed
        {
            if changedFields.contains(.filename) {
                logger.error("Tried to modify filename of already trashed item. This is not supported.", [.item: modifiedItem])
            }

            logger.info("Tried to trash item that is in fact already trashed.", [.item: modifiedItem])

            return (modifiedItem, nil)
        } else if changedFields.contains(.parentItemIdentifier) && newParentItemIdentifier == .trashContainer {
            let (_, capabilities, _, error) = await remoteInterface.currentCapabilities(account: account, options: .init(), taskHandler: { _ in })

            guard let capabilities, error == .success else {
                logger.error("Could not acquire capabilities during item move to trash, won't proceed.", [.item: modifiedItem, .error: error])
                return (nil, error.fileProviderError)
            }

            guard capabilities.files?.undelete == true else {
                logger.error("Cannot delete item as server does not support trashing.", [.item: modifiedItem])
                return (nil, NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
            }

            // We can't just move files into the trash, we need to issue a deletion; let's handle it
            // Rename the item if necessary before doing the trashing procedures
            if changedFields.contains(.filename) {
                let currentParentItemRemotePath = modifiedItem.metadata.serverUrl
                let (renameModifiedItem, renameError) = await modifiedItem.move(
                    newFileName: itemTarget.filename,
                    newParentItemIdentifier: modifiedItem.parentItemIdentifier,
                    newParentItemRemotePath: currentParentItemRemotePath,
                    domain: domain,
                    progress: progress,
                    dbManager: dbManager
                )

                if let renameModifiedItem, renameError == nil {
                    modifiedItem = renameModifiedItem
                } else if (renameError as? NSFileProviderError)?.code == .filenameCollision {
                    // The name only matters inside the local trash. The server trash keeps its own names and the trashed item is matched by its identifier, so trash it under its current name.
                    logger.info("Trashing the item under its current name because another item already has its new name.", [.item: modifiedItem.itemIdentifier, .name: itemTarget.filename])
                } else {
                    logger.error("Could not rename pre-trash item.", [.item: modifiedItem.itemIdentifier, .error: renameError])
                    return (nil, renameError)
                }
            }

            let (trashedItem, trashingError) = await Self.trash(modifiedItem, account: account, dbManager: dbManager, domain: domain, log: logger.log)

            guard trashingError == nil else {
                return (modifiedItem, trashingError)
            }

            modifiedItem = trashedItem
        } else if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier) {
            // Recover the item first
            if modifiedItem.parentItemIdentifier != itemTarget.parentItemIdentifier &&
                modifiedItem.parentItemIdentifier == .trashContainer &&
                modifiedItem.metadata.isTrashed
            {
                let (restoredItem, restoreError) = await Self.restoreFromTrash(
                    modifiedItem,
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    domain: domain,
                    log: logger.log
                )
                guard restoreError == nil else {
                    return (modifiedItem, restoreError)
                }
                modifiedItem = restoredItem
            }

            // Maybe during the untrashing the item's intended modifications were complete.
            // If not the case, or the item modification does not involve untrashing, move/rename.
            if (changedFields.contains(.filename) && modifiedItem.filename != itemTarget.filename) ||
                (changedFields.contains(.parentItemIdentifier) &&
                    modifiedItem.parentItemIdentifier != itemTarget.parentItemIdentifier)
            {
                let (renameModifiedItem, renameError) = await modifiedItem.move(
                    newFileName: itemTarget.filename,
                    newParentItemIdentifier: newParentItemIdentifier,
                    newParentItemRemotePath: newParentItemRemoteUrl,
                    hasNewContents: changedFields.contains(.contents) && newContents != nil && (syncsBundle || !isFolder),
                    domain: domain,
                    progress: progress,
                    dbManager: dbManager
                )

                guard renameError == nil, let renameModifiedItem else {
                    return (nil, renameError)
                }

                modifiedItem = renameModifiedItem
            }
        }

        if syncsBundle, changedFields.contains(.contents), newParentItemIdentifier != .trashContainer {
            guard let newContents else {
                logger.error("Bundle contents changed but no contents were given.", [.item: modifiedItem])
                return (nil, NSFileProviderError(.cannotSynchronize))
            }

            // The bundle's file uploads count for the bundle item, so Finder shows their progress on it.
            let bundleItemIdentifier = modifiedItem.itemIdentifier
            let registerTask: @Sendable (URLSessionTask) -> Void = { task in
                if let domain {
                    NSFileProviderManager(for: domain)?.register(task, forItemWithIdentifier: bundleItemIdentifier, completionHandler: { _ in })
                }
            }
            var outcome = await BundleSync.uploadChanges(
                bundleAt: newContents,
                to: newServerUrlFileName,
                itemIdentifier: bundleItemIdentifier.rawValue,
                baseContentVersion: Self.contentVersion(of: baseVersion),
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                progress: progress,
                taskHandler: registerTask,
                log: logger.log
            )
            // Deleted on the server while it was edited here: the edit wins, as for a file.
            if outcome.error.isNotFoundError || outcome.error.isConflictError {
                switch await modifiedItem.prepareUploadAfterDeletion(to: newServerUrlFileName, dbManager: dbManager) {
                    case .ready:
                        let uploadError = await BundleSync.uploadNew(
                            bundleAt: newContents,
                            to: newServerUrlFileName,
                            itemIdentifier: bundleItemIdentifier.rawValue,
                            account: account,
                            remoteInterface: remoteInterface,
                            dbManager: dbManager,
                            progress: progress,
                            taskHandler: registerTask,
                            log: logger.log
                        )
                        outcome = BundleSync.Outcome(error: uploadError)
                        if uploadError == .success {
                            // The folders created again have new identifiers.
                            Self.signalWorkingSet(domain: domain)
                        }

                    case .notDeleted:
                        break

                    case .moved:
                        progress.completedUnitCount = progress.totalUnitCount
                        Self.signalWorkingSet(domain: domain)
                        return (nil, Self.movedOnServerError)

                    case let .failed(error):
                        progress.completedUnitCount = progress.totalUnitCount
                        logger.error("Could not restore the deleted folder of the edited bundle.", [.item: modifiedItem, .error: error])
                        return (nil, error)
                }
            }
            let copyError: (any Error)? = if outcome.isConflict {
                await BundleSync.uploadConflictCopy(
                    bundleAt: newContents,
                    nextTo: newServerUrlFileName,
                    itemIdentifier: bundleItemIdentifier.rawValue,
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    progress: progress,
                    taskHandler: registerTask,
                    log: logger.log
                )
            } else {
                nil
            }
            // Also after an error or when nothing had to go up, so the system's global upload progress doesn't stay short.
            progress.completedUnitCount = progress.totalUnitCount

            guard outcome.error == .success else {
                logger.error("Could not upload bundle changes.", [.item: modifiedItem, .error: outcome.error])
                // The system would delete the edited bundle if it was reported as missing.
                guard !outcome.error.isNotFoundError else {
                    Self.signalWorkingSet(domain: domain)
                    return (nil, NSFileProviderError(.cannotSynchronize))
                }
                return (nil, outcome.error.transientItemError ?? outcome.error.fileProviderError ?? NSFileProviderError(.cannotSynchronize))
            }
            if let copyError {
                return (nil, copyError)
            }
            if outcome.isConflict {
                // Makes the copy show up on the Mac.
                Self.signalWorkingSet(domain: domain)
            }

            return await Self.bundleItem(
                at: newServerUrlFileName,
                parentItemIdentifier: newParentItemIdentifier,
                keepDownloaded: modifiedItem.metadata.keepDownloaded,
                serverHasMore: outcome.serverHasMore,
                isConflict: outcome.isConflict,
                account: account,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                log: logger.log
            )
        }

        guard !isFolder else {
            logger.debug("System requested modification for folder of something other than folder name. This is not supported.", [.item: modifiedItem])
            return (modifiedItem, nil)
        }

        guard newParentItemIdentifier != .trashContainer else {
            logger.debug("System requested modification of item in trash. This is not supported.", [.item: modifiedItem])
            return (modifiedItem, nil)
        }

        if changedFields.contains(.contents) {
            logger.debug("Item content modified.", [.item: modifiedItem])

            let newCreationDate = itemTarget.creationDate ?? creationDate
            let newContentModificationDate =
                itemTarget.contentModificationDate ?? contentModificationDate

            let (contentModifiedItem, contentError) = await modifiedItem.modifyContents(
                contents: newContents,
                remotePath: newServerUrlFileName,
                newCreationDate: newCreationDate,
                newContentModificationDate: newContentModificationDate,
                baseVersion: baseVersion,
                options: options,
                forcedChunkSize: forcedChunkSize,
                domain: domain,
                progress: progress,
                dbManager: dbManager,
                appProxy: appProxy
            )

            guard contentError == nil, let contentModifiedItem else {
                logger.error("Could not modify contents.", [.item: modifiedItem, .error: contentError])
                return (nil, contentError)
            }

            modifiedItem = contentModifiedItem
        }

        logger.debug("All modifications processed.", [.item: modifiedItem])
        return (modifiedItem, nil)
    }
}
