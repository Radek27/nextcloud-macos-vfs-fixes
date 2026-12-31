//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import RealmSwift
import TestInterface
import XCTest

///
/// The contents of a trashed folder stay in that folder, keep their identifiers and can be deleted.
///
/// The server lists trashed items under their bare file id and with a deletion time after the name, as the remote items here do.
///
final class TrashedFolderTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    static let dbManager = FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    private var keepAliveRealm: Realm?
    private var rootItem: MockRemoteItem!
    private var rootTrashItem: MockRemoteItem!
    private var remoteInterface: MockRemoteInterface!

    private var trash: String { Self.account.trashUrl }
    private let serverName = "Race.app.d1234567890"

    override func setUp() async throws {
        try await super.setUp()
        _ = Self.dbManager
        Realm.Configuration.defaultConfiguration.inMemoryIdentifier = name
        keepAliveRealm = Self.dbManager.ncDatabase()
        rootItem = MockRemoteItem.rootItem(account: Self.account)
        rootTrashItem = MockRemoteItem.rootTrashItem(account: Self.account)
        remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: rootTrashItem)
        await TrashbinListingCache.shared.reset()
    }

    override func tearDown() async throws {
        rootItem.children = []
        rootTrashItem.children = []
        keepAliveRealm = nil
        try await super.tearDown()
    }

    @discardableResult
    private func remote(_ id: String, _ name: String, in parent: MockRemoteItem, directory: Bool = false, originalLocation: String? = nil) -> MockRemoteItem {
        let item = MockRemoteItem(
            identifier: id,
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: directory,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl,
            trashbinOriginalLocation: originalLocation
        )
        item.parent = parent
        parent.children.append(item)
        return item
    }

    @discardableResult
    private func row(_ fileId: String, _ name: String, at serverUrl: String, directory: Bool = false, originalLocation: String = "") -> SendableItemMetadata {
        var metadata = SendableItemMetadata(ocId: "0\(fileId)ocx", fileName: name, account: Self.account)
        metadata.fileId = fileId
        metadata.serverUrl = serverUrl
        metadata.directory = directory
        metadata.uploaded = true
        if !originalLocation.isEmpty {
            metadata.trashbinFileName = (originalLocation as NSString).lastPathComponent
            metadata.trashbinOriginalLocation = originalLocation
        }
        Self.dbManager.addItemMetadata(metadata)
        return metadata
    }

    private func item(_ metadata: SendableItemMetadata, in parent: NSFileProviderItemIdentifier) -> Item {
        Item(metadata: metadata, parentItemIdentifier: parent, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
    }

    private func stored(_ metadata: SendableItemMetadata) -> SendableItemMetadata? {
        Self.dbManager.itemMetadata(ocId: metadata.ocId)
    }

    // MARK: - Identifiers

    func testMissingIdentifiersNeverMatch() {
        func same(_ remote: (String, String), _ local: (String, String)) -> Bool {
            TrashEntryMatching.isSame(remoteOcId: remote.0, remoteFileId: remote.1, localOcId: local.0, localFileId: local.1)
        }
        XCTAssertTrue(same(("12", ""), ("012ocx", "12")))
        XCTAssertTrue(same(("x", "12"), ("012ocx", "12")))
        XCTAssertTrue(same(("012ocx", ""), ("012ocx", "")))
        XCTAssertFalse(same(("12", ""), ("013ocx", "")))
        XCTAssertFalse(same(("", ""), ("", "")))
        // Created on this Mac: the database has no file id.
        XCTAssertTrue(same(("1717451", "1717451"), ("01717451ocxsqlzozdwk", "")))
        XCTAssertFalse(same(("717451", ""), ("01717451ocxsqlzozdwk", "")))
        XCTAssertFalse(same(("12", ""), ("12-abc", "")))
        XCTAssertFalse(same(("0", ""), ("00ocx", "")))
    }

    func testRowWithoutFileIdIsNotTakenForDeleted() {
        var metadata = row("7", "new.txt", at: trash)
        metadata.fileId = ""
        let entry = remote("7", "new.txt.d1", in: rootTrashItem, originalLocation: "new.txt")
        XCTAssertTrue(Enumerator.orphans(among: [metadata], remoteItems: [entry.toNKTrash()], account: Self.account).isEmpty)
        XCTAssertEqual(Enumerator.orphans(among: [metadata], remoteItems: [], account: Self.account).count, 1)
    }

    /// The new name in the trash was not learned when the item was moved there.
    func testRestoringFindsTheNameTheServerGave() async throws {
        var metadata = row("7", "run.sh", at: trash)
        metadata.fileId = ""
        metadata.isExecutable = true
        Self.dbManager.addItemMetadata(metadata)
        remote(metadata.ocId, "run.sh.d1", in: rootTrashItem, originalLocation: "run.sh")

        let (restored, error) = await Item.restoreFromTrash(item(metadata, in: .trashContainer), account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, domain: nil, log: FileProviderLogMock())

        XCTAssertNil(error)
        XCTAssertEqual(restored.filename, "run.sh")
        XCTAssertEqual(rootItem.children.map(\.name), ["run.sh"])
        XCTAssertTrue(rootTrashItem.children.isEmpty)
        XCTAssertEqual(stored(metadata)?.isExecutable, true)
    }

    // MARK: - Parent

    func testItemInTrashedFolderReportsThatFolderAsParent() {
        let app = row("1", serverName, at: trash, directory: true)
        let contents = row("2", "Contents", at: trash + "/" + serverName, directory: true)
        let orphan = row("3", "lost", at: trash + "/Unknown.d1")

        func parent(_ metadata: SendableItemMetadata) -> NSFileProviderItemIdentifier? {
            Self.dbManager.itemMetadataWithLocalParent(.init(metadata.ocId))?.parent
        }
        XCTAssertEqual(parent(app), .trashContainer)
        XCTAssertEqual(parent(contents), .init(app.ocId))
        XCTAssertEqual(parent(orphan), .trashContainer)
    }

    // MARK: - Permissions

    /// The system locks an item that may not be renamed or moved, and the trashed folder that holds it cannot be deleted.
    /// The server tells "GD" for what is inside a trashed folder.
    func testItemsInTrashedFolderAreNotLocked() {
        let needed: NSFileProviderItemCapabilities = [.allowsDeleting, .allowsRenaming, .allowsReparenting]
        var folder = row("2", "Contents", at: trash + "/" + serverName, directory: true)
        var file = row("3", "Info.plist", at: trash + "/" + serverName)

        for permissions in ["GD", ""] {
            folder.permissions = permissions
            file.permissions = permissions
            XCTAssertTrue(item(folder, in: .trashContainer).capabilities.isSuperset(of: needed))
            XCTAssertTrue(item(file, in: .trashContainer).capabilities.isSuperset(of: needed))
        }

        // Outside the trash the permissions of the server count.
        file.permissions = "GD"
        file.serverUrl = Self.account.davFilesUrl
        XCTAssertFalse(item(file, in: .rootContainer).capabilities.contains(.allowsRenaming))
    }

    // MARK: - Trashing

    func testContentsFollowTheServersNameWhenTheirListingFails() async {
        let remoteApp = remote("app", "Race.app", in: rootItem, directory: true)
        let remoteContents = remote("contents", "Contents", in: remoteApp, directory: true)
        let remoteFile = remote("info", "Info.plist", in: remoteContents)
        let app = remoteApp.toItemMetadata(account: Self.account)
        for metadata in [app, remoteContents.toItemMetadata(account: Self.account), remoteFile.toItemMetadata(account: Self.account)] {
            Self.dbManager.addItemMetadata(metadata)
        }
        remoteInterface.enumerateErrorBySuffix = ["Race.app (trashed)": NKError(statusCode: 503, fallbackDescription: "Unavailable")]

        let (_, error) = await item(app, in: .rootContainer).modify(
            itemTarget: item(app, in: .trashContainer),
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )

        XCTAssertNotNil(error)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "contents")?.serverUrl, trash + "/Race.app (trashed)")
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "info")?.serverUrl, trash + "/Race.app (trashed)/Contents")
    }

    /// Trash a folder while a scan of its old location takes it for deleted, and check that its contents stay in it.
    private func assertContentsStay(listingFails: Bool = false, whenScanInterferes interfere: @escaping () -> Void, line: UInt = #line) async throws {
        let remoteApp = remote("app", "Race.app", in: rootItem, directory: true)
        let remoteContents = remote("contents", "Contents", in: remoteApp, directory: true)
        let remoteFile = remote("info", "Info.plist", in: remoteContents)
        let app = remoteApp.toItemMetadata(account: Self.account)
        for metadata in [app, remoteContents.toItemMetadata(account: Self.account), remoteFile.toItemMetadata(account: Self.account)] {
            Self.dbManager.addItemMetadata(metadata)
        }
        remoteInterface.deleteCallHandler = interfere
        if listingFails {
            remoteInterface.enumerateErrorBySuffix = ["Race.app (trashed)": NKError(statusCode: 503, fallbackDescription: "Unavailable")]
        }

        let (_, error) = await item(app, in: .rootContainer).modify(
            itemTarget: item(app, in: .trashContainer),
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )

        XCTAssertEqual(error != nil, listingFails, line: line)
        for (ocId, parent) in [("app", NSFileProviderItemIdentifier.trashContainer), ("contents", .init("app")), ("info", .init("contents"))] {
            let found = Self.dbManager.itemMetadataWithLocalParent(.init(ocId))
            XCTAssertEqual(found?.parent, parent, ocId, line: line)
            XCTAssertEqual(found?.metadata.deleted, false, ocId, line: line)
            XCTAssertEqual(found?.metadata.isTrashed, true, ocId, line: line)
        }
    }

    func testContentsStayWhenScanMarksTheFolderDeleted() async throws {
        try await assertContentsStay {
            _ = Self.dbManager.depth1ReadUpdateItemMetadatas(account: Self.account.ncKitAccount, serverUrl: Self.account.davFilesUrl, updatedMetadatas: [], keepExistingDownloadState: true)
        }
    }

    func testContentsStayWhenScanRemovedTheirRows() async throws {
        try await assertContentsStay(whenScanInterferes: Self.removeAllRows)
    }

    func testContentsStayWhenScanRemovedTheirRowsAndTheirListingFails() async throws {
        try await assertContentsStay(listingFails: true, whenScanInterferes: Self.removeAllRows)
    }

    private static func removeAllRows() {
        let database = dbManager.ncDatabase()
        // swiftlint:disable:next force_try
        try! database.write { database.delete(database.objects(RealmItemMetadata.self)) }
    }

    // MARK: - Changes of the trash

    func testContentsOfTrashedFolderAreGoneOnlyWithIt() async throws {
        remote("1", serverName, in: rootTrashItem, directory: true, originalLocation: "Race.app")
        // Stored with its old name, as after a trashing whose result was not found.
        let app = row("1", "Race.app", at: trash, directory: true)
        let contents = row("2", "Contents", at: trash + "/Race.app", directory: true)
        let purged = row("3", "Old.app.d1", at: trash, directory: true)
        let purgedContents = row("4", "Contents", at: trash + "/Old.app.d1", directory: true)

        let enumerator = try Enumerator(enumeratedItemIdentifier: .trashContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges()

        let deleted = Set(observer.deletedItemIdentifiers.map(\.rawValue))
        XCTAssertEqual(deleted, [purged.ocId, purgedContents.ocId])
        XCTAssertFalse(deleted.contains(app.ocId) || deleted.contains(contents.ocId))
    }

    // MARK: - Deleting

    func testDeletingItemInTrashedFolderUsesTheFoldersNameOnTheServer() async {
        let remoteApp = remote("1", serverName, in: rootTrashItem, directory: true, originalLocation: "Race.app")
        let remoteContents = remote("2", "Contents", in: remoteApp, directory: true)
        remote("3", "MacOS", in: remoteContents, directory: true)
        row("1", "Race.app", at: trash, directory: true)
        let contents = row("2", "Contents", at: trash + "/Race.app", directory: true)
        let macOS = row("3", "MacOS", at: trash + "/Race.app/Contents", directory: true)

        let error = await item(macOS, in: .init(contents.ocId)).delete(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertEqual(remoteInterface.lastDeleteRemotePath, trash + "/" + serverName + "/Contents/MacOS")
        XCTAssertEqual(stored(macOS)?.deleted, true)
        XCTAssertEqual(stored(contents)?.deleted, false)
    }

    func testDeletingItemWhoseTrashedFolderIsGoneSucceeds() async {
        row("1", "Race.app", at: trash, directory: true)
        let contents = row("2", "Contents", at: trash + "/Race.app", directory: true)

        let error = await item(contents, in: .trashContainer).delete(dbManager: Self.dbManager)

        XCTAssertNil(error)
        XCTAssertNil(remoteInterface.lastDeleteRemotePath)
        XCTAssertEqual(stored(contents)?.deleted, true)
    }

    // MARK: - Listing

    func testListingTrashedFolderKeepsIdentifiersAndHidesTheManifest() async throws {
        UserDefaults.standard.set(true, forKey: BundleSync.enabledDefaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: BundleSync.enabledDefaultsKey) }

        let remoteApp = remote("1", serverName, in: rootTrashItem, directory: true)
        remote("2", "Contents", in: remoteApp, directory: true)
        remote("9", BundleManifest.fileName, in: remoteApp)
        let app = row("1", serverName, at: trash, directory: true, originalLocation: "Apps/Race.app")
        let contents = row("2", "Contents", at: trash + "/" + serverName, directory: true)
        let manifest = row("9", BundleManifest.fileName, at: trash + "/" + serverName)

        let read = await Enumerator.readServerUrl(trash + "/" + serverName, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())

        XCTAssertNil(read.error)
        let listed = try XCTUnwrap(read.metadatas)
        XCTAssertTrue(listed.contains { $0.ocId == contents.ocId })
        XCTAssertFalse(listed.contains { $0.fileName == BundleManifest.fileName || $0.ocId == "1" || $0.ocId == "2" })
        XCTAssertNotEqual(stored(manifest)?.deleted, false)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: "1"))
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: "2"))
        XCTAssertEqual(stored(app)?.trashbinOriginalLocation, "Apps/Race.app")
        XCTAssertEqual(stored(app)?.trashbinFileName, "Race.app")
        XCTAssertTrue(remoteInterface.bundleMarkedIds.isEmpty)
    }

    // MARK: - Moving out

    /// The server restores only whole trashed items, so this has to fail without a change to either side.
    func testMovingItemOutOfTrashedFolderFailsWithoutHarm() async {
        let remoteApp = remote("1", serverName, in: rootTrashItem, directory: true, originalLocation: "Race.app")
        remote("2", "Info.plist", in: remoteApp)
        let app = row("1", serverName, at: trash, directory: true, originalLocation: "Race.app")
        let file = row("2", "Info.plist", at: trash + "/" + serverName)

        let (_, error) = await item(file, in: .init(app.ocId)).modify(
            itemTarget: item(file, in: .rootContainer),
            changedFields: [.parentItemIdentifier],
            contents: nil,
            dbManager: Self.dbManager
        )

        XCTAssertNotNil(error)
        XCTAssertEqual(stored(file)?.serverUrl, trash + "/" + serverName)
        XCTAssertEqual(stored(file)?.deleted, false)
        XCTAssertEqual(remoteApp.children.count, 1)
        XCTAssertTrue(rootItem.children.isEmpty)
    }
}
