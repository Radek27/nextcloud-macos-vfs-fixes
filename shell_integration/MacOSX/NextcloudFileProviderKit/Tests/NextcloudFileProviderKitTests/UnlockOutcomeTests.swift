//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudFileProviderKit
import NextcloudKit
import Testing

struct UnlockOutcomeTests {
    /// The `{DAV:}prop` body files_lock sends with a refused `UNLOCK`.
    private static func lockPropBody(ownerType: Int, owner: String, displayName: String, editor: String, time: Int, timeout: Int) -> Data {
        Data("""
        <?xml version="1.0"?>
        <d:prop xmlns:d="DAV:" xmlns:nc="http://nextcloud.org/ns">
          <d:getetag>"abc123"</d:getetag>
          <nc:lock>1</nc:lock>
          <nc:lock-owner-type>\(ownerType)</nc:lock-owner-type>
          <nc:lock-owner>\(owner)</nc:lock-owner>
          <nc:lock-owner-displayname>\(displayName)</nc:lock-owner-displayname>
          <nc:lock-owner-editor>\(editor)</nc:lock-owner-editor>
          <nc:lock-time>\(time)</nc:lock-time>
          <nc:lock-timeout>\(timeout)</nc:lock-timeout>
          <nc:lock-token>files_lock/71d1d7a5-2488-44b1-a42d-3d50de2bde33</nc:lock-token>
        </d:prop>
        """.utf8)
    }

    @Test func successMeansUnlocked() {
        #expect(UnlockOutcome(unlockError: nil) == .unlocked)
        #expect(UnlockOutcome(unlockError: .success) == .unlocked)
    }

    @Test func preconditionFailedMeansAlreadyUnlocked() {
        let error = NKError(statusCode: 412, fallbackDescription: "Precondition Failed")
        #expect(UnlockOutcome(unlockError: error) == .alreadyUnlocked)
    }

    @Test func lockedCarriesTheLockFromTheResponseBody() throws {
        let body = Self.lockPropBody(ownerType: 1, owner: "richdocuments", displayName: "Nextcloud Office", editor: "richdocuments", time: 1_764_500_000, timeout: 1800)
        let error = NKError(statusCode: 423, fallbackDescription: "Locked", responseData: body)

        guard case let .refused(lock) = UnlockOutcome(unlockError: error) else {
            Issue.record("Expected a refused outcome.")
            return
        }

        let parsed = try #require(lock)
        #expect(parsed.ownerType == .app)
        #expect(parsed.owner == "richdocuments")
        #expect(parsed.ownerDisplayName == "Nextcloud Office")
        #expect(parsed.ownerEditor == "richdocuments")
        #expect(parsed.time == Date(timeIntervalSince1970: 1_764_500_000))
        #expect(parsed.expiryDate == Date(timeIntervalSince1970: 1_764_501_800))
    }

    @Test func lockedWithoutReadableBodyIsStillRefused() {
        #expect(UnlockOutcome(unlockError: NKError(statusCode: 423, fallbackDescription: "Locked")) == .refused(nil))
        let garbage = NKError(statusCode: 423, fallbackDescription: "Locked", responseData: Data("not xml".utf8))
        #expect(UnlockOutcome(unlockError: garbage) == .refused(nil))
    }

    @Test func otherErrorsFailWithTheirDescription() {
        let error = NKError(statusCode: 500, fallbackDescription: "Internal Server Error")
        #expect(UnlockOutcome(unlockError: error) == .failed(error.errorDescription))
    }

    @Test(arguments: [0, -60])
    func lockWithoutTimeoutNeverExpires(timeout: Int) throws {
        let body = Self.lockPropBody(ownerType: 2, owner: "alice", displayName: "Alice", editor: "", time: 1_764_500_000, timeout: timeout)
        let lock = try #require(NKLock(data: body))
        #expect(lock.expiryDate == nil)
    }

    @Test func lockFromLockedFileKeepsTheHolder() throws {
        var file = NKFile()
        file.lock = true
        file.lockOwner = "alice"
        file.lockOwnerDisplayName = "Alice"
        file.lockOwnerType = NKLockType.token.rawValue
        file.lockTime = Date(timeIntervalSince1970: 1_764_500_000)
        file.lockTimeOut = Date(timeIntervalSince1970: 1_764_503_600)

        let lock = try #require(NKLock(lockedFile: file))
        #expect(lock.owner == "alice")
        #expect(lock.ownerDisplayName == "Alice")
        #expect(lock.ownerType == .token)
        #expect(lock.time == file.lockTime)
        #expect(lock.expiryDate == file.lockTimeOut)
    }

    @Test func lockFromLockedFileFallsBackToOwnerIdAndNeverExpires() throws {
        var file = NKFile()
        file.lock = true
        file.lockOwner = "richdocuments"
        file.lockOwnerType = NKLockType.app.rawValue
        file.lockTime = Date(timeIntervalSince1970: 1_764_500_000)

        let lock = try #require(NKLock(lockedFile: file))
        #expect(lock.ownerDisplayName == "richdocuments")
        #expect(lock.ownerType == .app)
        #expect(lock.expiryDate == nil)
    }

    @Test func unlockedFileHasNoLock() {
        var file = NKFile()
        file.lockOwner = "alice"
        #expect(NKLock(lockedFile: file) == nil)
    }

    @Test func lockWithoutTimesNeverExpires() {
        let lock = NKLock(owner: "alice", ownerEditor: "", ownerType: .user, ownerDisplayName: "Alice", time: nil, timeOut: nil, token: nil)
        #expect(lock.expiryDate == nil)
    }
}
