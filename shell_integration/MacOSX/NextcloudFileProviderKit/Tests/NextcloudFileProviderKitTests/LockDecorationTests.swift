//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import TestInterface
import XCTest

///
/// The Finder "locked" badge appears exactly when a server lock keeps this client from writing the file.
///
/// XCTest rather than Swift Testing: badge identifiers derive from `Bundle.main.bundleIdentifier`, which is only set
/// under the XCTest runner.
///
final class LockDecorationTests: NextcloudFileProviderKitTestCase {
    private static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")

    private static func item(_ configure: (inout SendableItemMetadata) -> Void) throws -> Item {
        let databaseDirectory = makeDatabaseDirectory()
        let dbManager = FilesDatabaseManager(account: account, databaseDirectory: databaseDirectory, fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

        var metadata = SendableItemMetadata(ocId: "locked-file-id", fileName: "Karat.xlsx", account: account)
        metadata.permissions = "RGDNVW"
        configure(&metadata)

        return Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: account, remoteInterface: MockRemoteInterface(account: account), dbManager: dbManager)
    }

    private static func hasLockedBadge(_ item: Item) -> Bool {
        item.decorations?.contains { $0.rawValue.hasSuffix(".locked") } == true
    }

    func testUnlockedFileHasNoBadge() throws {
        let item = try Self.item { _ in }
        XCTAssertNil(item.decorations)
    }

    func testFileLockedBySomeoneElseShowsTheBadge() throws {
        let item = try Self.item { metadata in
            metadata.lock = true
            metadata.lockOwner = "another-user"
            metadata.lockOwnerType = NKLockType.user.rawValue
            metadata.lockTimeOut = Date().addingTimeInterval(3600)
        }

        XCTAssertTrue(Self.hasLockedBadge(item))
        XCTAssertFalse(item.capabilities.contains(.allowsWriting))
    }

    func testAppLockShowsTheBadge() throws {
        let item = try Self.item { metadata in
            metadata.lock = true
            metadata.lockOwner = "richdocuments"
            metadata.lockOwnerType = NKLockType.app.rawValue
        }

        XCTAssertTrue(Self.hasLockedBadge(item))
    }

    func testOwnTokenLockWithStoredTokenHasNoBadge() throws {
        let item = try Self.item { metadata in
            metadata.lock = true
            metadata.lockOwner = Self.account.id
            metadata.lockOwnerType = NKLockType.token.rawValue
            metadata.lockToken = "files_lock/local-token"
        }

        XCTAssertFalse(Self.hasLockedBadge(item))
        XCTAssertTrue(item.capabilities.contains(.allowsWriting))
    }

    func testOwnTokenLockWithoutStoredTokenShowsTheBadge() throws {
        let item = try Self.item { metadata in
            metadata.lock = true
            metadata.lockOwner = Self.account.id
            metadata.lockOwnerType = NKLockType.token.rawValue
            metadata.lockToken = nil
        }

        XCTAssertTrue(Self.hasLockedBadge(item))
    }

    func testLockedFolderHasNoBadge() throws {
        let item = try Self.item { metadata in
            metadata.directory = true
            metadata.lock = true
            metadata.lockOwner = "another-user"
        }

        XCTAssertFalse(Self.hasLockedBadge(item))
    }

    func testKeepDownloadedAndLockedShowsBothBadges() throws {
        let item = try Self.item { metadata in
            metadata.keepDownloaded = true
            metadata.lock = true
            metadata.lockOwner = "another-user"
        }

        let names = try XCTUnwrap(item.decorations).map(\.rawValue)
        XCTAssertEqual(names.count, 2)
        XCTAssertTrue(names.contains { $0.hasSuffix(".keep-downloaded") })
        XCTAssertTrue(names.contains { $0.hasSuffix(".locked") })
    }
}
