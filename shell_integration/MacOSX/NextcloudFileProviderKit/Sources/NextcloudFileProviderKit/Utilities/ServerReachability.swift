//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

///
/// Tracks whether the server of an account can be reached, from the outcome of the extension's own requests.
///
/// The app checks the connection on its own and can stay connected over a route the extension does not use (for
/// example connections opened before a VPN came up). Without this, the app showed "Syncing" while every request of
/// the extension timed out. A few connection failures in a row mark the server unreachable; the first answer from the
/// server, whatever its status, marks it reachable again.
///
final class ServerReachability: @unchecked Sendable {
    static let shared = ServerReachability()

    ///
    /// Connection failures in a row after which the server counts as unreachable.
    ///
    static let failureThreshold = 3

    private let lock = NSLock()
    private var consecutiveFailures: [String: Int] = [:]
    private var unreachable: Set<String> = []
    private var observers: [String: @Sendable (Bool) -> Void] = [:]

    ///
    /// Whether the error means the request never got an answer from the server.
    ///
    static func isConnectionFailure(_ error: NKError) -> Bool {
        switch error.errorCode {
        case NSURLErrorTimedOut,
             NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorSecureConnectionFailed,
             NSURLErrorInternationalRoamingOff,
             NSURLErrorDataNotAllowed:
            return true
        default:
            return false
        }
    }

    ///
    /// Record the outcome of a request. Cancelled requests say nothing about the connection and are ignored.
    ///
    func record(_ error: NKError, account: String) {
        guard error.errorCode != NSURLErrorCancelled else {
            return
        }

        let failed = Self.isConnectionFailure(error)

        lock.lock()
        let wasUnreachable = unreachable.contains(account)

        if failed {
            let failures = (consecutiveFailures[account] ?? 0) + 1
            consecutiveFailures[account] = failures
            if failures >= Self.failureThreshold {
                unreachable.insert(account)
            }
        } else {
            consecutiveFailures[account] = 0
            unreachable.remove(account)
        }

        let isUnreachable = unreachable.contains(account)
        let observer = observers[account]
        lock.unlock()

        if wasUnreachable != isUnreachable {
            observer?(isUnreachable)
        }
    }

    func isUnreachable(account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return unreachable.contains(account)
    }

    ///
    /// Call `observer` whenever the server of `account` becomes unreachable or reachable again. Replaces an earlier observer.
    ///
    func observe(account: String, _ observer: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        observers[account] = observer
        lock.unlock()
    }

    func reset(account: String) {
        lock.lock()
        consecutiveFailures[account] = nil
        unreachable.remove(account)
        observers[account] = nil
        lock.unlock()
    }
}
