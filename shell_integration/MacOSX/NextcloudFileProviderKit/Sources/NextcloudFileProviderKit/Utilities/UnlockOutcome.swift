//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

///
/// What a request to remove a file lock on the server resulted in.
///
/// The files_lock app answers an `UNLOCK` it refuses with `423 Locked` and the current lock properties in the body,
/// and an `UNLOCK` of a file without a lock with `412 Precondition Failed`.
///
public enum UnlockOutcome: Equatable, Sendable {
    /// The server removed the lock.
    case unlocked

    /// The file had no lock (any more), so the requested state is already reached.
    case alreadyUnlocked

    /// The server refused because the lock belongs to someone else. Carries the lock from the response body, if it could be read.
    case refused(NKLock?)

    /// Any other failure, with the description to show.
    case failed(String)

    ///
    /// Classifies the error returned by `NextcloudKit.lockUnlockFile(…shouldLock: false…)`.
    ///
    /// - Parameter error: `nil` or `.success` when the request succeeded.
    ///
    public init(unlockError error: NKError?) {
        guard let error, error != .success else {
            self = .unlocked
            return
        }

        switch error.errorCode {
        case 412:
            self = .alreadyUnlocked
        case 423:
            self = .refused(error.responseData.flatMap { NKLock(data: $0) })
        default:
            self = .failed(error.errorDescription)
        }
    }
}

public extension NKLock {
    ///
    /// The lock a `PROPFIND` reported for `file`, or `nil` if the file has none.
    ///
    init?(lockedFile file: NKFile) {
        guard file.lock else {
            return nil
        }

        self.init(
            owner: file.lockOwner,
            ownerEditor: file.lockOwnerEditor,
            ownerType: NKLockType(rawValue: file.lockOwnerType) ?? .user,
            ownerDisplayName: file.lockOwnerDisplayName.isEmpty ? file.lockOwner : file.lockOwnerDisplayName,
            time: file.lockTime,
            timeOut: file.lockTimeOut,
            token: nil
        )
    }

    ///
    /// When the lock runs out, or `nil` if it never does.
    ///
    /// The server reports a lock without expiry as a timeout of `0`, or as a negative one on older files_lock versions,
    /// which makes ``timeOut`` fall on or before ``time``.
    ///
    var expiryDate: Date? {
        guard let time, let timeOut, timeOut > time else {
            return nil
        }

        return timeOut
    }
}
