//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

/// What one upload attempt returned.
struct UploadOutcome {
    var ocId: String?
    var etag: String?
    var date: Date?
    var size: Int64?
    var error: NKError
}

extension UploadOutcome {
    /// Nothing had to be uploaded, as the server's file already has the content.
    init(alreadyOnServer file: NKFile) {
        self.init(ocId: file.ocId, etag: file.etag, date: file.date, size: file.size, error: .success)
    }
}

/// How an upload that the server refused because the file changed there was settled.
enum UploadConflictResolution {
    /// The upload was repeated, or was not needed. Handle the outcome like that of any other upload.
    case uploaded(UploadOutcome)
    /// The server's version stays, the Mac's version is on the server as a separate file.
    case savedAsCopy(Item)
    /// The server's version differs and no copy was wanted. Nothing was uploaded.
    case conflict
    /// Nothing was overwritten and nothing is lost; the system tries again.
    case failed(any Error)
}

///
/// Marks the content version of an item whose content on the Mac was saved as a conflict copy and still has to be
/// replaced by the server's version. An edit based on such a version must never go over the server's file.
///
let conflictContentVersionSuffix = "#conflict"

///
/// Name for the copy that keeps the Mac's version of a file, e.g. `Report (conflict from Mac 2026-12-29 142530).docx`.
///
/// It deliberately avoids "(conflicted copy": the desktop client on other computers treats such names as local-only
/// conflict files and would not download them.
///
/// - Parameters:
///   - date: When the Mac's version was changed. The same edit gives the same name, so a retry finds its own copy.
///   - attempt: 1 for the first name to try; higher numbers are added to the name.
///
func conflictCopyFileName(for fileName: String, date: Date, attempt: Int, timeZone: TimeZone = .current) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd HHmmss"

    var marker = " (conflict from Mac \(formatter.string(from: date)))"
    if attempt > 1 {
        marker += " \(attempt)"
    }

    var stem = fileName
    var suffix = ""
    if let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex {
        let candidate = String(fileName[dot...])
        // Something this long is no extension, and it could not be kept within the length limit.
        if candidate.count > 1, candidate.utf8.count <= 32 {
            stem = String(fileName[..<dot])
            suffix = candidate
        }
    }

    // The server allows 250 characters, macOS 255 bytes; stay clear of both.
    let maxStemBytes = 240 - marker.utf8.count - suffix.utf8.count
    while stem.utf8.count > maxStemBytes, !stem.isEmpty {
        stem.removeLast()
    }
    return stem + marker + suffix
}

/// The server's answer to a lookup of a single file.
enum ServerFileLookup {
    case found(NKFile)
    /// Something has the name, but it is a folder.
    case folder
    case missing
    case failed(any Error)
}

/// Whether the server's file still has the content `metadata` describes. Locking, tags or a move change the etag
/// without touching the content, so the etag cannot tell.
func hasUnchangedContent(_ serverFile: NKFile, comparedTo metadata: SendableItemMetadata) -> Bool {
    serverFile.ocId == metadata.ocId
        && serverFile.size == metadata.size
        && abs(serverFile.date.timeIntervalSince(metadata.date)) < 1
}

extension Item {
    /// Outside the `NSFileProviderError` domain, so that the system tries the change again later.
    static func retryableConflictError(_ description: String) -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [
            NSLocalizedDescriptionKey: description
        ])
    }

    ///
    /// Settle an upload the server refused with 412 because its file is not the one the edit was based on.
    ///
    /// macOS only makes conflict copies itself for apps that ask for it (`.failOnConflict`). For every other save the
    /// extension has to keep both versions: the server's file is left alone and the Mac's version is uploaded next to it.
    ///
    /// - Parameters:
    ///   - metadata: The item's database row.
    ///   - editsPresentedVersion: Whether the edit was based on the version the row describes, so that the row can tell
    ///     if the content on the server is still the same.
    ///   - lockHeaders: The headers that present our lock token, empty without one. Needed to write to the locked file.
    ///   - savesCopy: Whether to keep the Mac's version as a copy. Otherwise a real conflict gives `.conflict`.
    ///   - copyBasePath: The path the copy's name is made from, if not `remotePath`.
    ///   - upload: Uploads the Mac's version to the given path with the given headers and chunk upload identifier.
    ///
    func resolveUploadConflict(
        localFile: URL,
        remotePath: String,
        metadata: SendableItemMetadata,
        editsPresentedVersion: Bool,
        lockHeaders: [String: String],
        savesCopy: Bool,
        copyBasePath: String? = nil,
        modificationDate: Date?,
        domain: NSFileProviderDomain?,
        progress: Progress,
        dbManager: FilesDatabaseManager,
        upload: (_ remotePath: String, _ headers: [String: String], _ uploadIdentifier: String) async -> UploadOutcome
    ) async -> UploadConflictResolution {
        let ocId = metadata.ocId
        let changedAgain = "Upload rejected: the file changed on the server since it was last synced."

        let serverFile: NKFile
        switch await lookUpServerFile(at: remotePath) {
            case let .failed(error):
                return .failed(error)

            case .folder:
                return .failed(Self.retryableConflictError("The server did not return the requested file."))

            case .missing:
                // Deleted on the server while it was edited here: the edit wins, as a deletion can be redone but
                // the edit cannot. The precondition keeps a file that appears there meanwhile.
                logger.info("The file is gone from the server. Uploading the edited version again.", [.item: itemIdentifier, .url: remotePath])
                let outcome = await upload(remotePath, ["If-None-Match": "*"], ocId)
                return outcome.error.isPreconditionFailedError
                    ? .failed(Self.retryableConflictError(changedAgain))
                    : .uploaded(outcome)

            case let .found(file):
                serverFile = file
        }

        if editsPresentedVersion, !serverFile.etag.isEmpty, hasUnchangedContent(serverFile, comparedTo: metadata) {
            logger.info("Only the etag changed on the server. Uploading again.", [.item: itemIdentifier, .url: remotePath])
            // The server refuses a token of a lock that is gone, so do not present it then.
            var headers = serverFile.lock ? lockHeaders : [:]
            headers["If-Match"] = "\"\(serverFile.etag)\""
            let outcome = await upload(remotePath, headers, ocId)
            if !lockHeaders.isEmpty, outcome.error.isPreconditionFailedError {
                // Most likely our token is stale. The caller drops it then.
                return .uploaded(outcome)
            }
            return outcome.error.isPreconditionFailedError
                ? .failed(Self.retryableConflictError(changedAgain))
                : .uploaded(outcome)
        }

        // An earlier attempt may have reached the server without its answer reaching us.
        switch await Self.hasSameContent(localFile, as: serverFile, at: remotePath, itemIdentifier: itemIdentifier, account: account, remoteInterface: remoteInterface, logger: logger) {
            case .none:
                return .failed(Self.retryableConflictError("Could not compare the file with the version on the server."))
            case .some(true):
                logger.info("The server already has this content.", [.item: itemIdentifier, .url: remotePath])
                return .uploaded(UploadOutcome(alreadyOnServer: serverFile))
            case .some(false):
                break
        }

        guard savesCopy else {
            return .conflict
        }

        let localDate = (try? FileManager.default.attributesOfItem(atPath: localFile.path))?[.modificationDate] as? Date
        if case let .failure(error) = await Self.saveConflictCopy(
            of: localFile,
            nextTo: copyBasePath ?? remotePath,
            date: modificationDate ?? localDate ?? Date(),
            itemIdentifier: itemIdentifier,
            uploadIdentifier: ocId + "-conflict",
            progress: progress,
            account: account,
            remoteInterface: remoteInterface,
            logger: logger,
            upload: upload
        ) {
            return .failed(error)
        }

        // The item now stands for the server's version, which the system has to fetch. Until it did, the file on the
        // Mac still has the old content, so its version must not look like the server's.
        let serverMetadata = serverFile.toItemMetadata()
        var newMetadata = dbManager.itemMetadata(ocId: ocId) ?? metadata
        newMetadata.etag = serverMetadata.etag
        newMetadata.fileProviderContentVersion = serverMetadata.etag + conflictContentVersionSuffix
        newMetadata.size = serverMetadata.size
        newMetadata.date = serverMetadata.date
        newMetadata.uploadDate = serverMetadata.uploadDate
        newMetadata.checksums = serverMetadata.checksums
        newMetadata.hasPreview = serverMetadata.hasPreview
        newMetadata.status = Status.normal.rawValue
        newMetadata.session = ""
        newMetadata.sessionError = ""
        newMetadata.sessionTaskIdentifier = 0
        newMetadata.uploaded = true
        dbManager.addItemMetadata(newMetadata)

        // Makes the copy show up on the Mac.
        Self.signalWorkingSet(domain: domain)

        let displayFileActions = await Item.typeHasApplicableContextMenuItems(account: account, remoteInterface: remoteInterface, candidate: newMetadata.contentType)
        return await .savedAsCopy(Item(
            metadata: newMetadata,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: displayFileActions,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log,
            shouldFetchContent: true
        ))
    }

    static func signalWorkingSet(domain: NSFileProviderDomain?) {
        if let domain, let manager = NSFileProviderManager(for: domain) {
            Task {
                try? await manager.signalEnumerator(for: .workingSet)
            }
        }
    }

    ///
    /// Settle the upload of a new file the server refused with 412 because something already has its name there, for
    /// example a file made on another device that this Mac has not listed yet.
    ///
    /// The server's file is never replaced. When it has other content, the Mac's file is uploaded under a conflict name
    /// and the created item gets that name; the server's file shows up on the Mac as an item of its own.
    ///
    /// - Returns: Where the file is on the server, and the outcome to handle like that of any other upload.
    ///
    static func resolveCreateConflict(
        localFile: URL,
        remotePath: String,
        itemIdentifier: NSFileProviderItemIdentifier,
        modificationDate: Date?,
        domain: NSFileProviderDomain?,
        progress: Progress,
        account: Account,
        remoteInterface: RemoteInterface,
        logger: FileProviderLogger,
        upload: (_ remotePath: String, _ headers: [String: String], _ uploadIdentifier: String) async -> UploadOutcome
    ) async -> Result<(remotePath: String, outcome: UploadOutcome), any Error> {
        switch await lookUpServerFile(at: remotePath, account: account, remoteInterface: remoteInterface, logger: logger) {
            case let .failed(error):
                return .failure(error)

            case .missing:
                logger.info("The name is free again on the server. Uploading again.", [.item: itemIdentifier, .url: remotePath])
                let outcome = await upload(remotePath, ["If-None-Match": "*"], itemIdentifier.rawValue)
                return outcome.error.isPreconditionFailedError
                    ? .failure(retryableConflictError("Upload rejected: a file of this name appeared on the server."))
                    : .success((remotePath, outcome))

            case let .found(serverFile):
                // An earlier attempt may have reached the server without its answer reaching us.
                switch await hasSameContent(localFile, as: serverFile, at: remotePath, itemIdentifier: itemIdentifier, account: account, remoteInterface: remoteInterface, logger: logger) {
                    case .none:
                        return .failure(retryableConflictError("Could not compare the file with the version on the server."))
                    case .some(true):
                        logger.info("The server already has this file.", [.item: itemIdentifier, .url: remotePath])
                        return .success((remotePath, UploadOutcome(alreadyOnServer: serverFile)))
                    case .some(false):
                        break
                }

            case .folder:
                break
        }

        let localDate = (try? FileManager.default.attributesOfItem(atPath: localFile.path))?[.modificationDate] as? Date
        let copy = await saveConflictCopy(
            of: localFile,
            nextTo: remotePath,
            date: modificationDate ?? localDate ?? Date(),
            itemIdentifier: itemIdentifier,
            uploadIdentifier: itemIdentifier.rawValue + "-conflict",
            progress: progress,
            account: account,
            remoteInterface: remoteInterface,
            logger: logger,
            upload: upload
        )
        if case .success = copy {
            // Makes the server's file show up on the Mac.
            signalWorkingSet(domain: domain)
        }
        return copy
    }

    /// Upload `localFile` under a free conflict name in the folder of `remotePath`. Returns the copy once it is there.
    private static func saveConflictCopy(
        of localFile: URL,
        nextTo remotePath: String,
        date: Date,
        itemIdentifier: NSFileProviderItemIdentifier,
        uploadIdentifier: String,
        progress: Progress,
        account: Account,
        remoteInterface: RemoteInterface,
        logger: FileProviderLogger,
        upload: (_ remotePath: String, _ headers: [String: String], _ uploadIdentifier: String) async -> UploadOutcome
    ) async -> Result<(remotePath: String, outcome: UploadOutcome), any Error> {
        guard let separator = remotePath.lastIndex(of: "/") else {
            return .failure(NSFileProviderError(.cannotSynchronize))
        }
        let folder = String(remotePath[...separator])
        let fileName = String(remotePath[remotePath.index(after: separator)...])

        for attempt in 1 ... 5 {
            if progress.isCancelled || Task.isCancelled {
                return .failure(CocoaError(.userCancelled))
            }

            let copyPath = folder + conflictCopyFileName(for: fileName, date: date, attempt: attempt)
            switch await lookUpServerFile(at: copyPath, account: account, remoteInterface: remoteInterface, logger: logger) {
                case let .failed(error):
                    return .failure(error)

                case .folder:
                    continue

                case let .found(existing):
                    switch await hasSameContent(localFile, as: existing, at: copyPath, itemIdentifier: itemIdentifier, account: account, remoteInterface: remoteInterface, logger: logger) {
                        case .none:
                            return .failure(retryableConflictError("Could not compare the file with its conflict copy on the server."))
                        case .some(true):
                            logger.info("The conflict copy is already on the server.", [.item: itemIdentifier, .url: copyPath])
                            return .success((copyPath, UploadOutcome(alreadyOnServer: existing)))
                        case .some(false):
                            continue
                    }

                case .missing:
                    let outcome = await upload(copyPath, ["If-None-Match": "*"], uploadIdentifier)
                    if outcome.error == .success {
                        logger.info("The server has another version of the file. Saved the Mac's version as a conflict copy.", [.item: itemIdentifier, .url: copyPath])
                        return .success((copyPath, outcome))
                    }
                    if outcome.error.isPreconditionFailedError {
                        continue
                    }

                    logger.error("Could not upload the conflict copy.", [.item: itemIdentifier, .url: copyPath, .error: outcome.error])
                    if let transientError = outcome.error.transientItemError {
                        return .failure(transientError)
                    }
                    // The item itself is still there, so never report it as missing.
                    guard !outcome.error.isNotFoundError, let error = outcome.error.fileProviderError else {
                        return .failure(NSFileProviderError(.cannotSynchronize))
                    }
                    return .failure(error)
            }
        }

        return .failure(retryableConflictError("Could not find a free name for the conflict copy."))
    }

    private func lookUpServerFile(at remotePath: String) async -> ServerFileLookup {
        await Self.lookUpServerFile(at: remotePath, account: account, remoteInterface: remoteInterface, logger: logger)
    }

    static func lookUpServerFile(at remotePath: String, account: Account, remoteInterface: RemoteInterface, logger: FileProviderLogger) async -> ServerFileLookup {
        let (_, files, _, error) = await remoteInterface.enumerate(
            remotePath: remotePath,
            depth: .target,
            showHiddenFiles: true,
            includeHiddenFiles: [],
            requestBody: nil,
            account: account,
            options: .init(),
            taskHandler: { _ in }
        )
        if error.isNotFoundError {
            return .missing
        }
        guard error == .success else {
            logger.error("Could not look up the file on the server.", [.url: remotePath, .error: error])
            if let lookupError = error.fileProviderError, [.serverUnreachable, .notAuthenticated].contains(lookupError.code) {
                return .failed(lookupError)
            }
            return .failed(retryableConflictError(error.errorDescription))
        }
        guard files.count == 1 || files.first?.directory == true, let file = files.first, file.fullUrlMatches(remotePath) else {
            logger.error("The lookup did not return exactly the requested file.", [.url: remotePath])
            return .failed(retryableConflictError("The server did not return the requested file."))
        }
        return file.directory ? .folder : .found(file)
    }

    /// Whether the server's file has the bytes of `localFile`; `nil` if that could not be found out.
    private static func hasSameContent(_ localFile: URL, as serverFile: NKFile, at remotePath: String, itemIdentifier: NSFileProviderItemIdentifier, account: Account, remoteInterface: RemoteInterface, logger: FileProviderLogger) async -> Bool? {
        guard let localSize = (try? FileManager.default.attributesOfItem(atPath: localFile.path))?[.size] as? Int64 else {
            return nil
        }
        guard localSize == serverFile.size else {
            return false
        }

        let download = FileManager.default.temporaryDirectory.appendingPathComponent("conflict-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: download) }
        let (_, _, error) = await remoteInterface.downloadAsync(
            serverUrlFileName: remotePath,
            fileNameLocalPath: download.path,
            account: account.ncKitAccount,
            options: .init(),
            requestHandler: { _ in },
            taskHandler: { _ in },
            progressHandler: { _ in }
        )
        guard error == .success,
              let localFingerprint = contentFingerprint(ofFileAt: localFile.path),
              let serverFingerprint = contentFingerprint(ofFileAt: download.path)
        else {
            logger.error("Could not compare with the file on the server.", [.item: itemIdentifier, .url: remotePath, .error: error])
            return nil
        }
        return localFingerprint == serverFingerprint
    }
}
