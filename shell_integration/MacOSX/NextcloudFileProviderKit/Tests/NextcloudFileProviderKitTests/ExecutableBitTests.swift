//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import RealmSwift
@testable import TestInterface
import XCTest

///
/// The server does not store that a file is executable, so reading a file from it again must not clear the bit.
///
final class ExecutableBitTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    static let dbManager = FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    private var keepAliveRealm: Realm?
    private var rootItem: MockRemoteItem!
    private var folder: MockRemoteItem!
    private var script: MockRemoteItem!
    private var remoteInterface: MockRemoteInterface!

    override func setUp() {
        super.setUp()
        _ = Self.dbManager
        Realm.Configuration.defaultConfiguration.inMemoryIdentifier = name
        keepAliveRealm = Self.dbManager.ncDatabase()

        rootItem = MockRemoteItem.rootItem(account: Self.account)
        folder = remote("folder", in: rootItem, directory: true)
        script = remote("run.sh", in: folder)
        remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        Self.dbManager.addItemMetadata(folder.toItemMetadata(account: Self.account))
        var row = script.toItemMetadata(account: Self.account)
        row.isExecutable = true
        row.keepDownloaded = true
        row.fileProviderContentVersion = "seen"
        Self.dbManager.addItemMetadata(row)
        // Changed on the server since, so that the row is written again.
        script.versionIdentifier = "changed"
        folder.versionIdentifier = "changed"
    }

    override func tearDown() {
        rootItem.children = []
        keepAliveRealm = nil
        super.tearDown()
    }

    private func remote(_ name: String, in parent: MockRemoteItem, directory: Bool = false) -> MockRemoteItem {
        let item = MockRemoteItem(
            identifier: name + "-id", versionIdentifier: "0", name: name, remotePath: parent.remotePath + "/" + name,
            directory: directory, data: directory ? nil : Data("#!/bin/sh".utf8), account: Self.account.ncKitAccount,
            username: Self.account.username, userId: Self.account.id, serverUrl: Self.account.serverUrl
        )
        item.parent = parent
        parent.children.append(item)
        return item
    }

    private func read(_ item: MockRemoteItem) async -> RemoteReadResult {
        await Enumerator.readServerUrl(item.remotePath, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
    }

    private func assertStored(file: StaticString = #filePath, line: UInt = #line) throws {
        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: script.identifier), file: file, line: line)
        XCTAssertEqual(stored.etag, "changed", "The row was not updated, so this proves nothing", file: file, line: line)
        XCTAssertTrue(stored.isExecutable, file: file, line: line)
    }

    func testListingTheFolderKeepsTheBit() async throws {
        let result = await read(folder)
        XCTAssertNil(result.error)
        let updated = try XCTUnwrap(result.changes?.updated.first { $0.ocId == script.identifier })
        XCTAssertTrue(updated.isExecutable)
        try assertStored()
    }

    func testReadingTheFileKeepsTheBitAndReportsTheMergedItem() async throws {
        let result = await read(script)
        XCTAssertNil(result.error)
        let updated = try XCTUnwrap(result.changes?.updated.first)
        XCTAssertTrue(updated.isExecutable)
        XCTAssertTrue(updated.keepDownloaded, "The system must be told the stored state, not the server's defaults")
        try assertStored()
    }

    func testPagedListingKeepsTheBit() throws {
        let merged = Self.dbManager.addItemMetadataPreservingLocalState(script.toItemMetadata(account: Self.account))
        XCTAssertTrue(merged.isExecutable)
        try assertStored()
    }

    func testNewIdentifierAtTheSamePathKeepsTheBit() {
        var received = script.toItemMetadata(account: Self.account)
        received.ocId = "recreated"
        XCTAssertTrue(Self.dbManager.addItemMetadataPreservingLocalState(received).isExecutable)
    }

    func testManifestDecidesInsideAnApp() {
        let wasEnabled = UserDefaults.standard.object(forKey: BundleSync.enabledDefaultsKey)
        UserDefaults.standard.set(true, forKey: BundleSync.enabledDefaultsKey)
        defer { UserDefaults.standard.set(wasEnabled, forKey: BundleSync.enabledDefaultsKey) }
        var received = SendableItemMetadata(ocId: "tool", fileName: "tool", account: Self.account)
        received.serverUrl = Self.account.davFilesUrl + "/Test.app/Contents"

        XCTAssertFalse(Self.dbManager.mergedExecutableBit(received: received, stored: true))
        received.isExecutable = true
        XCTAssertTrue(Self.dbManager.mergedExecutableBit(received: received, stored: false))
    }

    func testBitIsNotInvented() {
        let received = script.toItemMetadata(account: Self.account)
        XCTAssertFalse(Self.dbManager.mergedExecutableBit(received: received, stored: false))
    }
}
