//  SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

extension NKError {
    static var noChangesErrorCode: Int {
        -200
    }

    var isCouldntConnectError: Bool {
        errorCode == -9999 || errorCode == -1001 || errorCode == -1004 || errorCode == -1005
            || errorCode == -1009 || errorCode == -1012 || errorCode == -1200 || errorCode == -1202
            || errorCode == 500 || errorCode == 503 || errorCode == 200
            // Gateway errors, a request timeout and rate limiting are temporary as well.
            || errorCode == 502 || errorCode == 504 || errorCode == 408 || errorCode == 429
    }

    ///
    /// An error for a condition that ends by itself, such as a file locked on the server, a chunked upload that must start over, or a full local disk while preparing an upload chunk, so that the system retries the operation on this item later.
    ///
    /// It is deliberately outside the `NSFileProviderError` domain: `cannotSynchronize` is not retried until the item changes again, and `serverUnreachable` would report the whole server as unreachable. The modification path returns the same kind of error for a rejected `If-Match`.
    ///
    var transientItemError: Error? {
        guard isLockedError || mustRestartChunkedUpload || isChunkUploadDiskFullError else {
            return nil
        }

        return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [
            NSLocalizedDescriptionKey: errorDescription
        ])
    }

    ///
    /// NextcloudKit could not find a local chunk file it expected while resuming a chunked upload ("File empty.").
    ///
    var isMissingLocalChunkError: Bool {
        let nsError = error as NSError
        return nsError.domain == "chunkedFile" && nsError.code == -6
    }

    ///
    /// The stored chunk list cannot be used any more, so the chunked upload must start over from the first chunk.
    ///
    var mustRestartChunkedUpload: Bool {
        if isMissingLocalChunkError {
            return true
        }
        let nsError = error as NSError
        guard nsError.domain == streamingChunkedUploadErrorDomain else {
            return false
        }
        return nsError.code == (NKError.chunkUploadPlanMismatch.error as NSError).code
            || nsError.code == (NKError.chunkUploadIncompleteOnServer.error as NSError).code
    }

    ///
    /// Not enough local disk space for the next upload chunk. Ends by itself once other uploads finish or space is
    /// freed, so it is retried instead of failing the item for good.
    ///
    var isChunkUploadDiskFullError: Bool {
        let nsError = error as NSError
        return nsError.domain == streamingChunkedUploadErrorDomain
            && nsError.code == (NKError.chunkUploadDiskFull.error as NSError).code
    }

    var isUnauthenticatedError: Bool {
        errorCode == -1013
    }

    var isGoingOverQuotaError: Bool {
        errorCode == 507
    }

    var isNotFoundError: Bool {
        errorCode == 404
    }

    /// Among others the answer to creating a folder, or moving an item, into a folder that does not exist.
    var isConflictError: Bool {
        errorCode == 409
    }

    var isPreconditionFailedError: Bool {
        errorCode == 412
    }

    var isLockedError: Bool {
        errorCode == 423
    }

    var isNoChangesError: Bool {
        errorCode == NKError.noChangesErrorCode
    }

    var isUnauthorizedError: Bool {
        errorCode == 401
    }

    var matchesCollisionError: Bool {
        errorCode == 405
    }

    ///
    /// Derive an `NSFileProviderError` based on ``errorCode``.
    ///
    var fileProviderError: NSFileProviderError? {
        if self == .success {
            nil
        } else if isNotFoundError {
            NSFileProviderError(.noSuchItem)
        } else if isCouldntConnectError {
            NSFileProviderError(.serverUnreachable)
        } else if isUnauthenticatedError || isUnauthorizedError {
            NSFileProviderError(.notAuthenticated)
        } else if isGoingOverQuotaError {
            NSFileProviderError(.insufficientQuota)
        } else if matchesCollisionError {
            NSFileProviderError(.filenameCollision)
        } else {
            NSFileProviderError(.cannotSynchronize)
        }
    }

    func fileProviderError(
        handlingNoSuchItemErrorUsingItemIdentifier identifier: NSFileProviderItemIdentifier
    ) -> Error? {
        if let transientItemError {
            return transientItemError
        }
        guard fileProviderError?.code == .noSuchItem else {
            return fileProviderError as Error?
        }
        return NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
    }

    func fileProviderError(
        handlingCollisionAgainstItemInRemotePath problemRemotePath: String,
        dbManager: FilesDatabaseManager,
        remoteInterface: RemoteInterface,
        log: any FileProviderLogging
    ) async -> Error? {
        if let transientItemError {
            return transientItemError
        }
        guard fileProviderError?.code == .filenameCollision else {
            return fileProviderError as Error?
        }
        guard let collidingItemMetadata = dbManager.itemMetadata(
            account: dbManager.account.ncKitAccount, locatedAtRemoteUrl: problemRemotePath
        ), let collidingItem = await Item.storedItem(
            identifier: .init(collidingItemMetadata.ocId),
            account: dbManager.account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            log: log
        ) else {
            return NSFileProviderError(.filenameCollision)
        }
        return NSError.fileProviderErrorForCollision(with: collidingItem)
    }
}
