//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import RealmSwift
import TestInterface
import UniformTypeIdentifiers
import XCTest

///
/// Server folders marked as bundles (``BundleMark``) are presented as packages, whatever apps are installed, so the
/// system gives them the bundle bit.
///
final class BundleMarkSyncTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    static let dbManager = FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    private var keepAliveRealm: Realm?
    private var rootItem: MockRemoteItem!
    private var remoteInterface: MockRemoteInterface!
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = Self.dbManager
        Realm.Configuration.defaultConfiguration.inMemoryIdentifier = name
        keepAliveRealm = Self.dbManager.ncDatabase()
        rootItem = MockRemoteItem.rootItem(account: Self.account)
        remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("BundleMarkSyncTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        UserDefaults.standard.set(true, forKey: BundleSync.enabledDefaultsKey)
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removeObject(forKey: BundleSync.enabledDefaultsKey)
        rootItem.children = []
        keepAliveRealm = nil
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private var files: String { Self.account.davFilesUrl }

    @discardableResult
    private func serverItem(_ name: String, in parent: MockRemoteItem? = nil, directory: Bool = true, data: Data? = nil) -> MockRemoteItem {
        let parent = parent ?? rootItem!
        let item = MockRemoteItem(
            identifier: "id-" + name,
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: directory,
            data: data,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        item.parent = parent
        parent.children.append(item)
        return item
    }

    /// The type a listing of the account root presents the folder named `name` with.
    private func listedType(of name: String) async throws -> UTType {
        let read = await Enumerator.readServerUrl(files, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertNil(read.error)
        let metadata = try XCTUnwrap(read.metadatas?.first { $0.fileName == name })
        return Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager).contentType
    }

    func testMarkedFolderOfUnknownTypeIsPresentedAsPackage() async throws {
        let folder = serverItem("Sample.zzqx")
        remoteInterface.bundleMarkedIds = [folder.identifier]

        let type = try await listedType(of: "Sample.zzqx")

        XCTAssertEqual(type, .package)
        XCTAssertTrue(Self.dbManager.isPresentedPackageOrInsideOne(folderUrl: folder.remotePath + "/Contents", homeUrl: files))
    }

    func testUnmarkedFolderStaysAFolder() async throws {
        let folder = serverItem("Sample.zzqx")
        let type = try await listedType(of: "Sample.zzqx")

        XCTAssertFalse(type.conforms(to: .package))
        XCTAssertFalse(Self.dbManager.isServerBundle(ocId: folder.identifier))
    }

    func testFolderTheSystemHoldsKeepsItsTypeWhenItsMarkChanges() async throws {
        // The system refuses an update that turns a folder it holds into a package, and then holds back every later
        // update of the folder, such as a rename.
        let folder = serverItem("Sample.zzqx")
        let type1 = try await listedType(of: "Sample.zzqx")
        XCTAssertFalse(type1.conforms(to: .package))

        remoteInterface.bundleMarkedIds = [folder.identifier]
        let type2 = try await listedType(of: "Sample.zzqx")

        XCTAssertFalse(type2.conforms(to: .package))
        XCTAssertFalse(Self.dbManager.isServerBundle(ocId: folder.identifier))
    }

    func testPackageTheSystemHoldsKeepsItsTypeWhenItsMarkIsLifted() async throws {
        let folder = serverItem("Sample.zzqx")
        remoteInterface.bundleMarkedIds = [folder.identifier]
        let type1 = try await listedType(of: "Sample.zzqx")
        XCTAssertEqual(type1, .package)

        remoteInterface.bundleMarkedIds = []
        let type2 = try await listedType(of: "Sample.zzqx")

        XCTAssertEqual(type2, .package)
    }

    func testMarkIsIgnoredWhileBundlesDoNotSync() async throws {
        let folder = serverItem("Sample.zzqx")
        remoteInterface.bundleMarkedIds = [folder.identifier]
        _ = try await listedType(of: "Sample.zzqx")

        UserDefaults.standard.set(false, forKey: BundleSync.enabledDefaultsKey)

        let type4 = try await listedType(of: "Sample.zzqx")


        XCTAssertFalse(type4.conforms(to: .package))
    }

    func testMarkedRegisteredPackageKeepsItsOwnType() async throws {
        let folder = serverItem("Note.rtfd")
        remoteInterface.bundleMarkedIds = [folder.identifier]

        let type5 = try await listedType(of: "Note.rtfd")


        XCTAssertEqual(type5, .rtfd)
    }

    func testMarkedAppSyncedInFolderModeStaysAFolder() async throws {
        let folder = serverItem("Test.app")
        remoteInterface.bundleMarkedIds = [folder.identifier]

        let type6 = try await listedType(of: "Test.app")


        XCTAssertEqual(type6, .folder)
    }

    func testListingOfAnUnmarkedBundleMarksIt() async throws {
        let folder = serverItem("Old.zzqx")
        serverItem(BundleManifest.fileName, in: folder, directory: false, data: Data("{}".utf8))
        _ = try await listedType(of: "Old.zzqx")

        let read = await Enumerator.readServerUrl(folder.remotePath, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertNil(read.error)

        XCTAssertEqual(remoteInterface.markAsBundleCalls, [folder.remotePath])
        XCTAssertTrue(remoteInterface.bundleMarkedIds.contains(folder.identifier))
        let type = try await listedType(of: "Old.zzqx")
        XCTAssertFalse(type.conforms(to: .package), "The system keeps the folder it already holds")

        _ = await Enumerator.readServerUrl(folder.remotePath, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertEqual(remoteInterface.markAsBundleCalls.count, 1, "A marked bundle is not marked again")
    }

    func testListingOfAPlainFolderDoesNotMarkIt() async throws {
        let folder = serverItem("Plain")
        serverItem("notes.txt", in: folder, directory: false, data: Data("x".utf8))

        _ = await Enumerator.readServerUrl(folder.remotePath, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())

        XCTAssertEqual(remoteInterface.markAsBundleCalls, [])
        XCTAssertFalse(Self.dbManager.isServerBundle(ocId: folder.identifier))
    }

    func testUploadedBundleIsMarkedAndPresentedAsPackage() async throws {
        let bundle = directory.appendingPathComponent("Sample.zzqx")
        try BundleManifestTests.makeBundle(at: bundle)
        let remotePath = files + "/Sample.zzqx"

        let uploadError = await BundleSync.uploadNew(bundleAt: bundle, to: remotePath, itemIdentifier: "bundle-id", account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, progress: Progress(), log: FileProviderLogMock())
        XCTAssertEqual(uploadError, .success)
        let (item, error) = await Item.bundleItem(at: remotePath, parentItemIdentifier: .rootContainer, keepDownloaded: false, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertNil(error)

        let folder = try XCTUnwrap(rootItem.children.first { $0.name == "Sample.zzqx" })
        XCTAssertTrue(remoteInterface.bundleMarkedIds.contains(folder.identifier), "The mark moves with the upload folder into place")
        XCTAssertEqual(try XCTUnwrap(item).contentType, .package)
        let type7 = try await listedType(of: "Sample.zzqx")

        XCTAssertEqual(type7, .package)
    }
}
