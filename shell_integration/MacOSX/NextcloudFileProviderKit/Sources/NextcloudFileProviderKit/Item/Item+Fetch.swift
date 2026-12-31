//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit
import UniformTypeIdentifiers

public extension Item {
    private func fetchDirectoryContents(
        itemIdentifier: NSFileProviderItemIdentifier,
        directoryLocalPath: String,
        directoryMetadata: SendableItemMetadata,
        domain: NSFileProviderDomain?,
        progress: Progress
    ) async throws {
        progress.totalUnitCount = 1 // Add 1 for final procedures
        // A throw part-way (e.g. a child deleted while the folder downloads) must not leave the system's global
        // download progress short of its total for good.
        defer { progress.completedUnitCount = progress.totalUnitCount }

        // Download *everything* within this directory. What we do:
        // 1. Enumerate the contents of the directory
        // 2. Download everything within this directory
        // 3. Detect child directories
        // 4. Repeat 1 -> 3 for each child directory
        let directoryRemotePath = directoryMetadata.remotePath()
        var remoteDirectories = [directoryMetadata]
        var downloadedFileOcIds: [String] = []
        while !remoteDirectories.isEmpty {
            let directory = remoteDirectories.removeFirst()
            let remoteDirectoryPath = directory.remotePath()
            let readResult = await Enumerator.readServerUrl(
                remoteDirectoryPath,
                account: account,
                sourceMetadata: directory,
                remoteInterface: remoteInterface,
                dbManager: dbManager,
                log: logger.log
            )

            if let readError = readResult.error, readError != .success {
                logger.error("Could not enumerate directory contents.", [.name: metadata.fileName, .url: remoteDirectoryPath, .error: readError])

                throw readError.fileProviderError(
                    handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier
                ) ?? NSFileProviderError(.cannotSynchronize)
            }

            guard var metadatas = readResult.metadatas else {
                logger.error("Could not fetch directory contents.", [.name: metadata.fileName, .url: remoteDirectoryPath])
                throw NSFileProviderError(.cannotSynchronize)
            }

            if !metadatas.isEmpty {
                metadatas.removeFirst() // Remove the dir itself
            }
            progress.totalUnitCount += Int64(metadatas.count)

            // Persist finished children in batches rather than one write each: every commit walks the whole database
            // file. Flush often enough that rows land well within the pending-materialization window.
            var finished: [SendableItemMetadata] = []
            var oldestFinished: Date?
            func flushFinished() {
                dbManager.addItemMetadatas(finished)
                finished.removeAll()
                oldestFinished = nil
            }

            do {
                for var metadata in metadatas {
                    let remotePath = metadata.remotePath()
                    let relativePath =
                        remotePath.replacingOccurrences(of: directoryRemotePath, with: "")
                    let childLocalPath = directoryLocalPath + relativePath

                    if metadata.directory {
                        remoteDirectories.append(metadata)
                        try FileManager.default.createDirectory(
                            at: URL(fileURLWithPath: childLocalPath),
                            withIntermediateDirectories: true,
                            attributes: nil
                        )
                    } else if let target = metadata.symlinkTarget {
                        // A link inside an app is not on the server, the listing took it from the app's manifest.
                        try? FileManager.default.removeItem(atPath: childLocalPath)
                        try FileManager.default.createSymbolicLink(atPath: childLocalPath, withDestinationPath: target)
                        progress.completedUnitCount += 1
                        continue
                    } else {
                        let identifier = NSFileProviderItemIdentifier(metadata.ocId)

                        let (_, _, error) = await remoteInterface.downloadAsync(
                            serverUrlFileName: remotePath,
                            fileNameLocalPath: childLocalPath,
                            account: account.ncKitAccount,
                            options: .init(),
                            requestHandler: { progress.setHandlersFromAfRequest($0) },
                            taskHandler: { task in
                                if let domain {
                                    NSFileProviderManager(for: domain)?.register(task, forItemWithIdentifier: identifier, completionHandler: { _ in })
                                }
                            },
                            progressHandler: { _ in }
                        )

                        ServerReachability.shared.record(error, account: account.ncKitAccount)

                        guard error == .success else {
                            logger.error("Could not acquire contents of item.", [.name: metadata.fileName, .url: remotePath, .error: error])
                            metadata.status = Status.downloadError.rawValue
                            metadata.sessionError = error.errorDescription
                            finished.append(metadata)
                            throw error.fileProviderError(
                                handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier
                            ) ?? NSFileProviderError(.cannotSynchronize)
                        }

                        if metadata.isExecutable {
                            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: childLocalPath)
                        }

                        // The system confirms this download only later, so hold the row against
                        // reconciliation, recording first so no pass sees `downloaded = true` without
                        // the entry.
                        dbManager.pendingMaterializations.recordDownloaded(identifier)
                    }

                    metadata.status = Status.normal.rawValue
                    metadata.downloaded = true
                    // HACK: We were previously failing to correctly set the uploaded state to true for
                    // enumerated items. Fix it now to ensure we do not show "waiting for upload" when
                    // having downloaded incorrectly enumerated files
                    metadata.uploaded = true
                    metadata.sessionError = ""
                    finished.append(metadata)
                    oldestFinished = oldestFinished ?? Date()
                    if finished.count >= 50 || Date().timeIntervalSince(oldestFinished ?? Date()) > 20 {
                        flushFinished()
                    }

                    if !metadata.directory {
                        downloadedFileOcIds.append(metadata.ocId)
                    }

                    progress.completedUnitCount += 1
                }
            } catch {
                flushFinished()
                throw error
            }
            flushFinished()
        }

        progress.completedUnitCount += 1 // Finish off

        // Downloading a folder materializes its descendant files without going
        // through the single-file `fetchContents` refresh below, and the
        // materialized-set observer sees no DB discrepancy (the rows are already
        // downloaded==true). Nudge the descendants' ancestor containers directly so
        // "Remove downloaded items" appears on the folder, its subfolders, and up
        // to the root (#10085).
        if let domain, let manager = NSFileProviderManager(for: domain), !downloadedFileOcIds.isEmpty {
            refreshRemoveDownloadVisibility(forAncestorsOfFileOcIds: Set(downloadedFileOcIds), manager: manager, dbManager: dbManager, logger: logger)
        }
    }

    ///
    /// Whether downloading this item gives the content of version `contentVersion`. Only the current content can be
    /// downloaded, so an older version is not available; `nil` asks for the latest one.
    ///
    /// Only the content part of the version counts: a rename or a lock changes the metadata part, not the bytes.
    ///
    internal func canProvideContents(ofVersion contentVersion: Data?) -> Bool {
        guard let contentVersion,
              contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent
        else {
            return true
        }
        return contentVersion == itemVersion.contentVersion
    }

    func fetchContents(
        domain: NSFileProviderDomain? = nil,
        progress: Progress = .init(),
        dbManager: FilesDatabaseManager
    ) async -> (URL?, Item?, Error?) {
        let ocId = itemIdentifier.rawValue
        guard metadata.classFile != "lock", !isLockFileName(filename) else {
            logger.info("System requested fetch of lock file, will just provide local contents URL if possible.", [.name: filename])

            if let domain, let localUrl = await localUrlForContents(domain: domain) {
                return (localUrl, self, nil)
            } else {
                logger.error("Could not get local content URL for lock file.")
                return (nil, self, NSFileProviderError(.excludedFromSync))
            }
        }

        // A link inside an app exists only in the app's manifest: build it here instead of downloading it.
        if let target = metadata.symlinkTarget {
            let linkURL = FileManager.default.temporaryDirectory.appendingPathComponent(metadata.ocId)
            do {
                try? FileManager.default.removeItem(at: linkURL)
                try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: target)
            } catch {
                logger.error("Could not create a link inside an app.", [.item: itemIdentifier, .error: error])
                return (nil, self, NSFileProviderError(.cannotSynchronize))
            }
            return (linkURL, self, nil)
        }

        // The system lists a folder and asks for the contents of packages only. So it holds this app as a package, from
        // before apps synced as folders. Handing it back as a folder is refused ("itemKindMismatch"), and the system then
        // drops the results of other items it was saving at the same time, such as finished uploads.
        if metadata.directory, BundleSync.isEnabled, BundleSync.isFolderModeAppName(filename), !dbManager.isAppHeldAsPackage(ocId: ocId) {
            logger.info("The system holds an app as a package, presenting it as one from now on.", [.item: itemIdentifier, .name: filename])
            dbManager.markAppAsPackage(ocId: ocId)
        }

        let serverUrlFileName = metadata.remotePath()

        logger.debug("Fetching item.", [.name: metadata.fileName, .url: serverUrlFileName])

        let localPath = FileManager.default.temporaryDirectory.appendingPathComponent(metadata.ocId)
        // Mark the item as downloading in memory only and persist once when the fetch ends: every write commit walks
        // the whole database file, and a cancelled fetch must not leave the row marked as downloading and not
        // downloaded.
        guard var updatedMetadata = dbManager.itemMetadata(ocId: metadata.ocId) else {
            logger.error("Could not acquire metadata, unable to fetch item.", [.item: itemIdentifier])

            return (
                nil,
                nil,
                NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier)
            )
        }
        updatedMetadata.status = Status.downloading.rawValue
        updatedMetadata.downloaded = false

        let isDirectory = contentType.conforms(to: .directory)
        var bundleManifest: BundleManifest?
        if isDirectory {
            logger.debug("is a directory, creating directory locally and fetching its contents.", [.item: ocId, .name: updatedMetadata.fileName])

            do {
                try FileManager.default.createDirectory(
                    at: localPath,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            } catch {
                logger.error("Could not create directory for item.", [.name: updatedMetadata.fileName, .error: error, .url: localPath])

                updatedMetadata.status = Status.downloadError.rawValue
                updatedMetadata.sessionError = error.localizedDescription
                dbManager.addItemMetadata(updatedMetadata)
                return (nil, nil, error)
            }

            do {
                try await fetchDirectoryContents(
                    itemIdentifier: itemIdentifier,
                    directoryLocalPath: localPath.path,
                    directoryMetadata: metadata,
                    domain: domain,
                    progress: progress
                )
                // A bundle stored by BundleSync carries a manifest: rebuild links, permissions and attributes from it.
                if isBundleOrPackage {
                    bundleManifest = BundleSync.restoreDownloadedBundle(at: localPath, log: logger.log)
                }
            } catch {
                logger.error("Could not fetch directory contents.", [.item: ocId, .error: error])

                updatedMetadata.status = Status.downloadError.rawValue
                updatedMetadata.sessionError = error.localizedDescription
                dbManager.addItemMetadata(updatedMetadata)
                return (nil, nil, error)
            }

        } else {
            // Finder draws the download pie from this progress; without a total it shows nothing.
            let expectedSize = max(updatedMetadata.size, 1)
            progress.totalUnitCount = expectedSize
            let itemIdentifier = itemIdentifier
            let (_, _, error) = await remoteInterface.downloadAsync(
                serverUrlFileName: serverUrlFileName,
                fileNameLocalPath: localPath.path,
                account: account.ncKitAccount,
                options: .init(),
                requestHandler: { progress.setHandlersFromAfRequest($0) },
                taskHandler: { task in
                    if let domain {
                        NSFileProviderManager(for: domain)?.register(task, forItemWithIdentifier: itemIdentifier, completionHandler: { _ in })
                    }
                },
                progressHandler: { downloadProgress in
                    progress.completedUnitCount = min(max(downloadProgress.completedUnitCount, 0), expectedSize)
                }
            )
            progress.completedUnitCount = expectedSize
            ServerReachability.shared.record(error, account: account.ncKitAccount)

            if progress.isCancelled, error != .success {
                // The system cancels a fetch e.g. when the user deletes the item while it downloads; it expects
                // NSUserCancelledError then (NSFileProviderReplicatedExtension.h, fetchContents).
                logger.info("Fetch of item was cancelled.", [.item: ocId, .name: updatedMetadata.fileName])
                return (nil, nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            }

            if error != .success {
                logger.error("Could not acquire contents of item.", [.item: ocId, .name: updatedMetadata.fileName, .error: error])

                updatedMetadata.status = Status.downloadError.rawValue
                updatedMetadata.sessionError = error.errorDescription
                dbManager.addItemMetadata(updatedMetadata)
                return (nil, nil, error.fileProviderError(
                    handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier
                ))
            }
        }

        logger.debug("Acquired contents of item.", [.item: ocId, .name: updatedMetadata.fileName])

        if !isDirectory, updatedMetadata.contentType != UTType.aliasFile.identifier {
            if let fileHandle = try? FileHandle(forReadingFrom: localPath) {
                let magic = fileHandle.readData(ofLength: 4)
                try? fileHandle.close()
                // Apple Bookmark/Alias format magic bytes: "book" (0x62 0x6F 0x6F 0x6B)
                if magic == Data([0x62, 0x6F, 0x6F, 0x6B]) {
                    logger.debug("Detected macOS alias file by magic number.", [.name: updatedMetadata.fileName])
                    updatedMetadata.contentType = UTType.aliasFile.identifier
                }
            }
        }

        updatedMetadata.status = Status.normal.rawValue
        updatedMetadata.downloaded = true
        // HACK: We were previously failing to correctly set the uploaded state to true for
        // enumerated items. Fix it now to ensure we do not show "waiting for upload" when
        // having downloaded incorrectly enumerated files
        updatedMetadata.uploaded = true
        updatedMetadata.sessionError = ""
        // The server's version has now replaced the content that was saved as a conflict copy.
        if updatedMetadata.fileProviderContentVersion?.hasSuffix(conflictContentVersionSuffix) == true {
            updatedMetadata.fileProviderContentVersion = updatedMetadata.etag
        }
        if isDirectory, isBundleOrPackage {
            dbManager.recordBundleManifestDownloaded(ocId: ocId, fingerprint: bundleManifest?.fingerprint, contentVersion: updatedMetadata.fileProviderContentVersion ?? updatedMetadata.etag)
        }

        // The system confirms this download only later, so hold the row against reconciliation,
        // recording first so no pass sees `downloaded = true` without the entry.
        dbManager.pendingMaterializations.recordDownloaded(itemIdentifier)

        dbManager.addItemMetadata(updatedMetadata)

        // A newly downloaded file changes the "Remove download" visibility of every
        // ancestor folder and the root. This must happen here, not via the
        // materialized-set observer: `downloaded` is already persisted above,
        // before the system re-enumerates its materialized set, so the observer's
        // reconciliation would see no change (#10085).
        if !isDirectory, let domain, let manager = NSFileProviderManager(for: domain) {
            refreshRemoveDownloadVisibility(forAncestorsOfFileOcIds: [ocId], manager: manager, dbManager: dbManager, logger: logger)
        }

        guard let parentItemIdentifier = await dbManager.parentItemIdentifierWithRemoteFallback(
            fromMetadata: metadata,
            remoteInterface: remoteInterface,
            account: account
        ) else {
            logger.error("Could not find parent item id for file.", [.name: metadata.fileName])

            return (nil, nil, NSFileProviderError(.cannotSynchronize))
        }

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: updatedMetadata.contentType)

        let fpItem = await Item(
            metadata: updatedMetadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log
        )

        return (localPath, fpItem, nil)
    }

    func fetchThumbnail(size: CGSize, domain _: NSFileProviderDomain? = nil) async -> (Data?, Error?) {
        guard let thumbnailUrl = metadata.thumbnailUrl(size: size) else {
            logger.debug("Unknown thumbnail URL.", [.item: itemIdentifier, .name: filename])
            return (nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
        }

        logger.debug("Fetching thumbnail.", [.name: filename, .url: thumbnailUrl])

        let (_, data, error) = await remoteInterface.downloadThumbnail(
            url: thumbnailUrl, account: account, options: .init(), taskHandler: { _ in }
        )

        if error != .success {
            logger.error("Could not acquire thumbnail.", [.item: itemIdentifier, .name: filename, .url: thumbnailUrl, .error: error])
        }

        return (data, error.fileProviderError(
            handlingNoSuchItemErrorUsingItemIdentifier: itemIdentifier
        ))
    }
}
