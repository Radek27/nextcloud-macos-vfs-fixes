//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

///
/// Syncs macOS bundles (packages such as `.app`, `.pages`, `.rtfd`) as plain server folders plus a ``BundleManifest``.
///
/// - A new bundle is uploaded into a hidden sibling folder, the manifest last, and then moved to its name in one
///   `MOVE`, so other devices never see half a bundle.
/// - A changed bundle uploads only the files whose checksum differs from the server's manifest, deletes what is gone,
///   and writes the new manifest last.
/// - A downloaded bundle is rebuilt from the manifest (links, permissions, extended attributes), see
///   ``restoreDownloadedBundle(at:log:)``.
///
/// Off unless the extension's user default `bundleSyncEnabled` is true; then bundles stay excluded as before.
///
public enum BundleSync {
    public static let enabledDefaultsKey = "bundleSyncEnabled"

    /// Files up to this size go up in parallel with a single PUT; larger ones use the chunked upload, one at a time.
    static let singleRequestLimit: Int64 = 100 * 1024 * 1024
    static let parallelUploads = 4

    ///
    /// How an upload went, and whether the server now holds files the local bundle lacks (it was merged, not
    /// mirrored), so the system should fetch the bundle again.
    ///
    struct Outcome: Equatable {
        var error: NKError
        var serverHasMore = false
    }

    public static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledDefaultsKey)
    }

    // MARK: - Upload

    ///
    /// Upload a bundle the server does not have at `remotePath`.
    ///
    static func uploadNew(
        bundleAt localURL: URL,
        to remotePath: String,
        itemIdentifier: String,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        log: any FileProviderLogging
    ) async -> NKError {
        let logger = FileProviderLogger(category: "BundleSync", log: log)

        expectUpload(of: localURL, progress: progress)
        let manifest: BundleManifest
        do {
            manifest = try BundleManifest.scan(localURL)
        } catch {
            logger.error("Could not read the bundle.", [.url: localURL, .error: error])
            return NKError(errorCode: NSURLErrorCannotOpenFile, errorDescription: error.localizedDescription)
        }

        guard let slash = remotePath.lastIndex(of: "/") else {
            return .urlError
        }
        let parentPath = String(remotePath[..<slash])
        let name = String(remotePath[remotePath.index(after: slash)...])
        let uploadPath = "\(parentPath)/.\(name)\(BundleManifest.uploadFolderMarker)\(UUID().uuidString.prefix(8))"

        let (_, _, _, folderError) = await remoteInterface.createFolder(remotePath: uploadPath, account: account, options: .init(), taskHandler: { _ in })
        guard folderError == .success else {
            logger.error("Could not create the upload folder.", [.url: uploadPath, .error: folderError])
            return folderError
        }

        var error = await send(
            BundleManifest.changes(from: BundleManifest(entries: [:]), to: manifest),
            manifest: manifest,
            from: localURL,
            to: uploadPath,
            itemIdentifier: itemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            progress: progress,
            taskHandler: taskHandler,
            log: log
        )

        if error == .success {
            (_, _, error) = await remoteInterface.move(remotePathSource: uploadPath, remotePathDestination: remotePath, overwrite: false, account: account, options: .init(), taskHandler: { _ in })
            if error != .success {
                logger.error("Could not move the uploaded bundle into place.", [.url: remotePath, .error: error])
            }
            // MOVE without overwrite answers 412 when the name is taken; report it like any other name collision.
            if error.errorCode == 412 {
                error = NKError(errorCode: 405, errorDescription: error.errorDescription)
            }
        }

        if error != .success {
            _ = await remoteInterface.delete(remotePath: uploadPath, account: account, options: .init(), taskHandler: { _ in })
        } else {
            logger.info("Uploaded bundle.", [.url: remotePath])
        }

        return error
    }

    ///
    /// Bring the bundle at `remotePath` up to date with the local bundle, sending only what changed.
    ///
    static func uploadChanges(
        bundleAt localURL: URL,
        to remotePath: String,
        itemIdentifier: String,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        log: any FileProviderLogging
    ) async -> Outcome {
        let logger = FileProviderLogger(category: "BundleSync", log: log)
        expectUpload(of: localURL, progress: progress)

        let (serverManifest, readError) = await readManifest(at: remotePath, account: account, remoteInterface: remoteInterface)
        guard readError == .success else {
            logger.error("Could not read the bundle's manifest on the server.", [.url: remotePath, .error: readError])
            return Outcome(error: readError)
        }

        let manifest: BundleManifest
        do {
            manifest = try BundleManifest.scan(localURL, reusingChecksumsFrom: serverManifest)
        } catch {
            logger.error("Could not read the bundle.", [.url: localURL, .error: error])
            return Outcome(error: NKError(errorCode: NSURLErrorCannotOpenFile, errorDescription: error.localizedDescription))
        }

        guard manifest != serverManifest else {
            logger.info("Bundle is unchanged.", [.url: remotePath])
            return Outcome(error: .success)
        }

        // Merge instead of mirror when the server copy is not fully known (no manifest: a plain folder synced before
        // bundle sync, or from another client), or when the change would delete more than half of the server's files:
        // that is far more likely a bundle not (fully) downloaded, or still being written, than a real edit, and must
        // never wipe the server copy. The merge deletes nothing and has the system fetch the bundle again.
        let serverFiles = serverManifest?.entries.filter { $0.value.type == .file }.map(\.key) ?? []
        let deletedFiles = serverFiles.filter { manifest.entries[$0]?.type != .file }.count
        if serverManifest == nil || (deletedFiles > 0 && deletedFiles * 2 > serverFiles.count) {
            if serverManifest != nil {
                logger.error("The change would delete \(deletedFiles) of \(serverFiles.count) files of the server copy: merging instead, nothing deleted.", [.url: remotePath])
            }
            return await adopt(bundleAt: localURL, to: remotePath, itemIdentifier: itemIdentifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, taskHandler: taskHandler, log: log)
        }

        let changes = BundleManifest.changes(from: serverManifest, to: manifest)
        logger.info("Updating bundle: \(changes.uploads.count) uploads, \(changes.deletions.count) deletions, \(changes.folders.count) new folders.", [.url: remotePath])

        let error = await send(changes, manifest: manifest, from: localURL, to: remotePath, itemIdentifier: itemIdentifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, taskHandler: taskHandler, log: log)
        return Outcome(error: error)
    }

    /// What a bundle folder on the server holds, relative to it (the manifest itself left out).
    struct ServerInventory {
        var files: [String: (size: Int64, date: Date)] = [:]
        var folders: Set<String> = []
    }

    ///
    /// List the bundle folder at `remotePath`, one level at a time, as servers may refuse depth infinity.
    ///
    static func serverInventory(at remotePath: String, account: Account, remoteInterface: RemoteInterface) async -> (ServerInventory, NKError) {
        var inventory = ServerInventory()
        var pending = [""]
        while let relativeDirectory = pending.popLast() {
            let directoryPath = relativeDirectory.isEmpty ? remotePath : remotePath + "/" + relativeDirectory
            let (_, files, _, error) = await remoteInterface.enumerate(remotePath: directoryPath, depth: .targetAndDirectChildren, showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, account: account, options: .init(), taskHandler: { _ in })
            guard error == .success else {
                return (inventory, error)
            }
            // The first result is the folder itself.
            for file in files.dropFirst() {
                let relativePath = relativeDirectory.isEmpty ? file.fileName : relativeDirectory + "/" + file.fileName
                if file.directory {
                    inventory.folders.insert(relativePath)
                    pending.append(relativePath)
                } else if relativePath != BundleManifest.fileName {
                    inventory.files[relativePath] = (file.size, file.date)
                }
            }
        }
        return (inventory, .success)
    }

    ///
    /// Take over a folder that already exists on the server at `remotePath` as this bundle, when the bundle is new to this
    /// Mac. A merge that never loses server data: nothing is deleted, a local file goes up only when the server lacks it
    /// or holds an older, different copy. The manifest describes the merged result.
    ///
    static func adopt(
        bundleAt localURL: URL,
        to remotePath: String,
        itemIdentifier: String,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        log: any FileProviderLogging
    ) async -> Outcome {
        let logger = FileProviderLogger(category: "BundleSync", log: log)
        expectUpload(of: localURL, progress: progress)

        let (serverManifest, readError) = await readManifest(at: remotePath, account: account, remoteInterface: remoteInterface)
        guard readError == .success else {
            logger.error("Could not read the bundle's manifest on the server.", [.url: remotePath, .error: readError])
            return Outcome(error: readError)
        }
        let (inventory, listError) = await serverInventory(at: remotePath, account: account, remoteInterface: remoteInterface)
        guard listError == .success else {
            logger.error("Could not list the bundle's folder on the server.", [.url: remotePath, .error: listError])
            return Outcome(error: listError)
        }

        let local: BundleManifest
        do {
            local = try BundleManifest.scan(localURL, reusingChecksumsFrom: serverManifest)
        } catch {
            logger.error("Could not read the bundle.", [.url: localURL, .error: error])
            return Outcome(error: NKError(errorCode: NSURLErrorCannotOpenFile, errorDescription: error.localizedDescription))
        }

        // Start from what the server holds, as far as known, then lay the local bundle over it.
        var merged = serverManifest ?? BundleManifest(entries: [:])
        var changes = BundleManifest.Changes()
        var keptServerCopies = 0
        for (path, entry) in local.entries {
            switch entry.type {
                case .dir:
                    if path != ".", !inventory.folders.contains(path) {
                        changes.folders.append(path)
                    }
                    merged.entries[path] = entry
                case .link:
                    // A server file or folder of the same name is kept; links live only in the manifest.
                    if inventory.files[path] == nil, !inventory.folders.contains(path) {
                        merged.entries[path] = entry
                    }
                case .file:
                    guard let server = inventory.files[path] else {
                        if !inventory.folders.contains(path) {
                            changes.uploads.append(path)
                            merged.entries[path] = entry
                        }
                        continue
                    }
                    let mtime = entry.mtime ?? 0
                    let sameContent = if let known = serverManifest?.entries[path], known.type == .file {
                        known.sha256 == entry.sha256
                    } else {
                        server.size == entry.size && abs(server.date.timeIntervalSince1970 - mtime) < 1
                    }
                    if sameContent {
                        merged.entries[path] = entry
                    } else if mtime > server.date.timeIntervalSince1970 {
                        changes.uploads.append(path)
                        merged.entries[path] = entry
                    } else {
                        // The server copy is newer: it stays, described only if the server manifest knew it.
                        keptServerCopies += 1
                        if serverManifest?.entries[path]?.type != .file {
                            merged.entries[path] = nil
                        }
                    }
            }
        }
        changes.folders.sort { $0.split(separator: "/").count == $1.split(separator: "/").count ? $0 < $1 : $0.split(separator: "/").count < $1.split(separator: "/").count }
        changes.uploads.sort()

        let serverOnlyFiles = inventory.files.keys.filter { local.entries[$0]?.type != .file }.count
        let serverHasMore = serverOnlyFiles > 0 || keptServerCopies > 0
        logger.info("Merging the bundle with the server folder: \(changes.uploads.count) uploads, \(changes.folders.count) new folders, \(keptServerCopies) newer server files kept, \(serverOnlyFiles) server-only files kept, nothing deleted.", [.url: remotePath])
        guard !changes.isEmpty || merged != serverManifest else {
            return Outcome(error: .success, serverHasMore: serverHasMore)
        }
        let error = await send(changes, manifest: merged, from: localURL, to: remotePath, itemIdentifier: itemIdentifier, account: account, remoteInterface: remoteInterface, dbManager: dbManager, progress: progress, taskHandler: taskHandler, log: log)
        return Outcome(error: error, serverHasMore: error == .success && serverHasMore)
    }

    ///
    /// Give the system a size for the bundle's upload before the slow part (checksumming every file), so Finder can
    /// show a pie at once instead of nothing. ``send`` later sets the real size of what goes up.
    ///
    static func expectUpload(of localURL: URL, progress: Progress) {
        guard progress.totalUnitCount <= 0 else {
            return
        }
        var bytes: Int64 = 0
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        if let enumerator = FileManager.default.enumerator(at: localURL, includingPropertiesForKeys: keys) {
            for case let url as URL in enumerator {
                if let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true {
                    bytes += Int64(values.fileSize ?? 0)
                }
            }
        }
        progress.totalUnitCount = max(bytes, 1) + 1
        progress.completedUnitCount = 0
    }

    ///
    /// Bytes sent so far for one bundle upload: files done plus the files still on their way, which upload in
    /// parallel and report from other threads.
    ///
    final class SentBytes: @unchecked Sendable {
        private let lock = NSLock()
        private let progress: Progress
        private var finished: Int64
        private var inFlight: [String: Int64] = [:]

        init(progress: Progress) {
            self.progress = progress
            finished = progress.completedUnitCount
        }

        func update(_ path: String, sent: Int64) {
            lock.withLock {
                inFlight[path] = max(sent, inFlight[path] ?? 0)
                publish()
            }
        }

        func finish(_ path: String, size: Int64) {
            lock.withLock {
                inFlight[path] = nil
                finished += size
                publish()
            }
        }

        private func publish() {
            // Never the last unit: that one is the manifest.
            let sent = finished + inFlight.values.reduce(0, +)
            progress.completedUnitCount = min(sent, max(progress.totalUnitCount - 1, 0))
        }
    }

    ///
    /// - Returns: The manifest, or `nil` with `.success` when the bundle has none.
    ///
    static func readManifest(at remotePath: String, account: Account, remoteInterface: RemoteInterface) async -> (BundleManifest?, NKError) {
        let (_, files, _, listError) = await remoteInterface.enumerate(remotePath: remotePath, depth: .targetAndDirectChildren, showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, account: account, options: .init(), taskHandler: { _ in })
        guard listError == .success else {
            return (nil, listError)
        }
        guard files.contains(where: { $0.fileName == BundleManifest.fileName }) else {
            return (nil, .success)
        }

        let localPath = FileManager.default.temporaryDirectory.appendingPathComponent("manifest-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: localPath) }
        let (_, _, downloadError) = await remoteInterface.downloadAsync(serverUrlFileName: remotePath + "/" + BundleManifest.fileName, fileNameLocalPath: localPath.path, account: account.ncKitAccount, options: .init(), requestHandler: { _ in }, taskHandler: { _ in }, progressHandler: { _ in })
        guard downloadError == .success else {
            return (nil, downloadError)
        }

        // An unreadable manifest is treated like a missing one: upload everything again.
        return ((try? Data(contentsOf: localPath)).flatMap { try? BundleManifest.decode($0) }, .success)
    }

    private static func send(
        _ changes: BundleManifest.Changes,
        manifest: BundleManifest,
        from localURL: URL,
        to remoteRoot: String,
        itemIdentifier: String,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
        log: any FileProviderLogging
    ) async -> NKError {
        let logger = FileProviderLogger(category: "BundleSync", log: log)
        let uploadBytes = changes.uploads.reduce(Int64(0)) { $0 + (manifest.entries[$1]?.size ?? 0) }
        // The last unit stands for the manifest, so the pie fills only when the bundle is complete on the server.
        progress.totalUnitCount = max(uploadBytes, 1) + 1
        progress.completedUnitCount = 0
        let sentBytes = SentBytes(progress: progress)

        for path in changes.deletions {
            let (_, _, error) = await remoteInterface.delete(remotePath: remoteRoot + "/" + path, account: account, options: .init(), taskHandler: { _ in })
            guard error == .success || error.errorCode == 404 else {
                logger.error("Could not delete a removed part of the bundle.", [.url: path, .error: error])
                return error
            }
        }

        for path in changes.folders {
            let (_, _, _, error) = await remoteInterface.createFolder(remotePath: remoteRoot + "/" + path, account: account, options: .init(), taskHandler: { _ in })
            guard error == .success || error.matchesCollisionError else {
                logger.error("Could not create a folder of the bundle.", [.url: path, .error: error])
                return error
            }
        }

        func modificationDate(_ path: String) -> Date? {
            manifest.entries[path]?.mtime.map { Date(timeIntervalSince1970: $0) }
        }

        let large = changes.uploads.filter { (manifest.entries[$0]?.size ?? 0) > singleRequestLimit }
        let small = changes.uploads.filter { (manifest.entries[$0]?.size ?? 0) <= singleRequestLimit }

        let smallError: NKError = await withTaskGroup(of: (String, NKError).self) { group in
            var next = small.makeIterator()
            var firstError = NKError.success

            func addNext() -> Bool {
                guard let path = next.next() else {
                    return false
                }
                group.addTask {
                    let (_, _, _, _, _, _, error) = await remoteInterface.upload(remotePath: remoteRoot + "/" + path, localPath: localURL.path + "/" + path, creationDate: nil, modificationDate: modificationDate(path), account: account, options: .init(), requestHandler: { _ in }, taskHandler: taskHandler, progressHandler: { sentBytes.update(path, sent: $0.completedUnitCount) })
                    return (path, error)
                }
                return true
            }

            for _ in 0 ..< parallelUploads where addNext() {}
            while let (path, error) = await group.next() {
                if error != .success {
                    logger.error("Could not upload a file of the bundle.", [.url: path, .error: error])
                    if firstError == .success {
                        firstError = error
                        group.cancelAll()
                    }
                    continue
                }
                sentBytes.finish(path, size: manifest.entries[path]?.size ?? 0)
                if firstError == .success {
                    _ = addNext()
                }
            }
            return firstError
        }
        guard smallError == .success else {
            return smallError
        }

        for path in large {
            let (_, _, _, _, error) = await upload(
                fileLocatedAt: localURL.path + "/" + path,
                toRemotePath: remoteRoot + "/" + path,
                usingRemoteInterface: remoteInterface,
                withAccount: account,
                forItemWithIdentifier: itemIdentifier + "/" + path,
                dbManager: dbManager,
                modificationDate: modificationDate(path),
                log: log,
                taskHandler: taskHandler,
                progressHandler: { sentBytes.update(path, sent: $0.completedUnitCount) }
            )
            guard error == .success else {
                logger.error("Could not upload a large file of the bundle.", [.url: path, .error: error])
                return error
            }
            sentBytes.finish(path, size: manifest.entries[path]?.size ?? 0)
        }

        // The manifest last: once it is there, the server copy is complete.
        let manifestURL = FileManager.default.temporaryDirectory.appendingPathComponent("manifest-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: manifestURL) }
        do {
            try manifest.encoded().write(to: manifestURL)
        } catch {
            return NKError(errorCode: NSURLErrorCannotWriteToFile, errorDescription: error.localizedDescription)
        }
        let (_, _, _, _, _, _, manifestError) = await remoteInterface.upload(remotePath: remoteRoot + "/" + BundleManifest.fileName, localPath: manifestURL.path, creationDate: nil, modificationDate: nil, account: account, options: .init(), requestHandler: { _ in }, taskHandler: { _ in }, progressHandler: { _ in })
        if manifestError != .success {
            logger.error("Could not upload the bundle's manifest.", [.url: remoteRoot, .error: manifestError])
        } else {
            // Listings of the parent then present the folder as a package, see `BundleMark`. Without the mark the
            // bundle is still complete; the next listing of the bundle itself sets it.
            let markError = await remoteInterface.markAsBundle(remotePath: remoteRoot, account: account, options: .init())
            if markError != .success {
                logger.error("Could not mark the bundle folder on the server.", [.url: remoteRoot, .error: markError])
            }
        }
        progress.completedUnitCount = progress.totalUnitCount
        return manifestError
    }

    // MARK: - Download

    ///
    /// Rebuild a bundle that was downloaded folder by folder to `localURL`, using the manifest downloaded with it,
    /// and remove the manifest from the bundle. A bundle without a manifest is left as downloaded.
    ///
    static func restoreDownloadedBundle(at localURL: URL, log: any FileProviderLogging) {
        let logger = FileProviderLogger(category: "BundleSync", log: log)
        let manifestURL = localURL.appendingPathComponent(BundleManifest.fileName)
        guard let data = try? Data(contentsOf: manifestURL) else {
            return
        }
        try? FileManager.default.removeItem(at: manifestURL)

        guard let manifest = try? BundleManifest.decode(data) else {
            logger.error("Could not read the bundle's manifest; keeping the bundle as downloaded.", [.url: localURL])
            return
        }

        let problems = manifest.apply(to: localURL)
        if problems.isEmpty {
            logger.info("Restored bundle from its manifest.", [.url: localURL])
        } else {
            logger.error("Restored bundle with differences: \(problems.prefix(20).joined(separator: "; "))", [.url: localURL])
        }
    }
}
