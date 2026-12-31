//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

extension Item {
    enum DeletionRecovery {
        /// The item is gone from the server and its folder is there (again), so it can be uploaded as a new one.
        case ready
        /// The item is still at its place on the server.
        case notDeleted
        /// The item, or a folder it was in, is somewhere else on the server.
        case moved
        case failed(Error)
    }

    /// The error for an edit of an item that is somewhere else on the server. The system tries again, and the upload goes
    /// to the new place once a scan has reported it.
    static var movedOnServerError: NSError {
        retryableConflictError("The item or its folder was moved on the server.")
    }

    ///
    /// Get the server ready for an edited item that was deleted there, possibly with the folders it is in.
    ///
    /// The edit wins over the deletion, as a deletion can be redone but the edit cannot. The system creates missing
    /// folders again only for new and moved items, so here the extension has to.
    ///
    /// A folder renamed or moved on another device is missing at its known path too. Creating it again would leave two
    /// of them, so the item and the missing folders are also searched by their file identifiers.
    ///
    func prepareUploadAfterDeletion(to remotePath: String, dbManager: FilesDatabaseManager) async -> DeletionRecovery {
        var missingFolders = [String]()
        var path = remotePath
        lookup: while path.hasPrefix(account.davFilesUrl + "/") {
            switch await Self.lookUpServerFile(at: path, account: account, remoteInterface: remoteInterface, logger: logger) {
                case .missing:
                    if path != remotePath {
                        missingFolders.append(path)
                    }
                case .folder where path != remotePath:
                    break lookup
                case .folder, .found:
                    return .notDeleted
                case let .failed(error):
                    return .failed(error)
            }
            path = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
        }

        let missingItems = [metadata] + missingFolders.compactMap {
            dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: $0)
        }
        if let recovery = await searchServer(for: missingItems) {
            return recovery
        }

        for folder in missingFolders.reversed() {
            logger.info("Creating the deleted folder of an edited item again.", [.item: itemIdentifier, .url: folder])
            let error = await createFolderWaitingForLock(at: folder)
            // Another edited item of the same folder may have been faster.
            guard error == .success || error.matchesCollisionError else {
                logger.error("Could not create the deleted folder again.", [.item: itemIdentifier, .url: folder, .error: error])
                if let transientError = error.transientItemError {
                    return .failed(transientError)
                }
                // The item itself is still there, so never report it as missing.
                guard !error.isNotFoundError, !error.isConflictError, let fileProviderError = error.fileProviderError else {
                    return .failed(Self.retryableConflictError(error.errorDescription))
                }
                return .failed(fileProviderError)
            }
        }
        return .ready
    }

    /// Search items missing at their known paths by their file identifiers.
    ///
    /// - Returns: `.moved` if one of them is somewhere else, `.failed` if that could not be found out, `nil` if all are gone.
    private func searchServer(for missingItems: [SendableItemMetadata]) async -> DeletionRecovery? {
        for fileId in missingItems.compactMap(\.serverFileId) {
            let (file, error) = await remoteInterface.file(withFileId: fileId, account: account)
            guard error == .success else {
                logger.error("Could not search the server for a missing item.", [.item: itemIdentifier, .error: error])
                return .failed(Self.retryableConflictError(error.errorDescription))
            }
            if let file {
                logger.info("The item or its folder was moved on the server.", [.item: itemIdentifier, .url: file.serverUrl + "/" + file.fileName])
                return .moved
            }
        }
        return nil
    }

    ///
    /// The error for a refused rename or move of an item that is somewhere else on the server.
    ///
    /// - Returns: An error for which the system tries again, `nil` if the item is still at `path` or was deleted.
    ///
    func errorIfMovedOnServer(from path: String, domain: NSFileProviderDomain?) async -> Error? {
        switch await Self.lookUpServerFile(at: path, account: account, remoteInterface: remoteInterface, logger: logger) {
            case .missing:
                break
            case .found, .folder:
                return nil
            case let .failed(error):
                return error
        }

        switch await searchServer(for: [metadata]) {
            case .moved:
                Self.signalWorkingSet(domain: domain)
                return Self.movedOnServerError
            case let .failed(error):
                return error
            case .ready, .notDeleted, nil:
                return nil
        }
    }

    ///
    /// Get the server ready for an edited item that could not be renamed or moved because it was deleted there.
    ///
    /// - Returns: The error for the system, `nil` if the item can be uploaded to its new place. It is never `noSuchItem`,
    ///   for which the system would delete the edited item.
    ///
    func prepareUploadAfterRefusedMove(
        _ moveError: NKError, from oldPath: String, to newPath: String, domain: NSFileProviderDomain?, dbManager: FilesDatabaseManager
    ) async -> Error? {
        switch await Self.lookUpServerFile(at: oldPath, account: account, remoteInterface: remoteInterface, logger: logger) {
            case .missing:
                break
            case .found, .folder:
                return moveError.isNotFoundError || moveError.isConflictError
                    ? Self.retryableConflictError(moveError.errorDescription)
                    : NSFileProviderError(.cannotSynchronize)
            case let .failed(error):
                return error
        }

        switch await prepareUploadAfterDeletion(to: newPath, dbManager: dbManager) {
            case .ready:
                logger.info("The item is gone from the server. Uploading the edited version to its new place.", [.item: itemIdentifier, .url: newPath])
                // Folders created again have new identifiers.
                Self.signalWorkingSet(domain: domain)
                return nil
            case .notDeleted:
                // Another item has the new name.
                return await NKError(errorCode: 405, errorDescription: "").fileProviderError(
                    handlingCollisionAgainstItemInRemotePath: newPath,
                    dbManager: dbManager,
                    remoteInterface: remoteInterface,
                    log: logger.log
                )
            case .moved:
                Self.signalWorkingSet(domain: domain)
                return Self.movedOnServerError
            case let .failed(error):
                return error
        }
    }

    ///
    /// Create a folder, trying again a few times while the server has it locked.
    ///
    /// When several items of one deleted folder were edited, they create it at the same time and the server may refuse
    /// all of them with 423. The random wait keeps them from colliding again.
    ///
    private func createFolderWaitingForLock(at remotePath: String) async -> NKError {
        var attempt = 1
        while true {
            let (_, _, _, error) = await remoteInterface.createFolder(remotePath: remotePath, account: account, options: .init(), taskHandler: { _ in })
            guard error.isLockedError, attempt < 4, !Task.isCancelled else {
                return error
            }
            attempt += 1
            try? await Task.sleep(for: .milliseconds(Int.random(in: 100 ... 1000)))
        }
    }
}

private extension SendableItemMetadata {
    /// The numeric identifier the server searches by. Items created on this Mac may only have the `ocId`, which starts
    /// with it, padded with zeros.
    var serverFileId: String? {
        fileId.isEmpty ? Int64(ocId.prefix { $0.isASCII && $0.isNumber }).map(String.init) : fileId
    }
}
