//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import NextcloudKit
import Testing

struct ServerReachabilityTests {
    private let timeout = NKError(errorCode: NSURLErrorTimedOut, errorDescription: "The request timed out.")
    private let tlsFailure = NKError(errorCode: NSURLErrorSecureConnectionFailed, errorDescription: "A TLS error caused the secure connection to fail.")
    private let notFound = NKError(errorCode: 404, errorDescription: "Not found")

    private final class Changes: @unchecked Sendable {
        var values: [Bool] = []
    }

    @Test func becomesUnreachableOnlyAfterThresholdOfFailuresInARow() {
        let reachability = ServerReachability()
        let changes = Changes()
        reachability.observe(account: "a") { changes.values.append($0) }

        reachability.record(timeout, account: "a")
        reachability.record(tlsFailure, account: "a")
        #expect(!reachability.isUnreachable(account: "a"))

        reachability.record(timeout, account: "a")
        #expect(reachability.isUnreachable(account: "a"))

        reachability.record(timeout, account: "a")
        #expect(changes.values == [true])
    }

    @Test func anyServerAnswerMakesItReachableAgain() {
        let reachability = ServerReachability()
        let changes = Changes()
        reachability.observe(account: "a") { changes.values.append($0) }

        for _ in 0 ..< ServerReachability.failureThreshold {
            reachability.record(timeout, account: "a")
        }
        reachability.record(notFound, account: "a")

        #expect(!reachability.isUnreachable(account: "a"))
        #expect(changes.values == [true, false])
    }

    @Test func successInBetweenResetsTheCount() {
        let reachability = ServerReachability()

        reachability.record(timeout, account: "a")
        reachability.record(timeout, account: "a")
        reachability.record(.success, account: "a")
        reachability.record(timeout, account: "a")
        reachability.record(timeout, account: "a")

        #expect(!reachability.isUnreachable(account: "a"))
    }

    @Test func cancelledRequestsAreIgnored() {
        let reachability = ServerReachability()

        for _ in 0 ..< ServerReachability.failureThreshold {
            reachability.record(timeout, account: "a")
        }
        reachability.record(.cancelled, account: "a")

        #expect(reachability.isUnreachable(account: "a"))
    }

    @Test func accountsAreTrackedSeparately() {
        let reachability = ServerReachability()

        for _ in 0 ..< ServerReachability.failureThreshold {
            reachability.record(timeout, account: "a")
        }

        #expect(reachability.isUnreachable(account: "a"))
        #expect(!reachability.isUnreachable(account: "b"))
    }
}
