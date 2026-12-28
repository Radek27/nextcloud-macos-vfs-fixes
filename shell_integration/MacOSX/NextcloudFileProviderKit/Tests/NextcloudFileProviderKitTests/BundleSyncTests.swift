//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import RealmSwift
import TestInterface
import XCTest

final class BundleSyncTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    static let dbManager = FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    private var keepAliveRealm: Realm?
    private var rootItem: MockRemoteItem!
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = Self.dbManager
        Realm.Configuration.defaultConfiguration.inMemoryIdentifier = name
        keepAliveRealm = Self.dbManager.ncDatabase()
        rootItem = MockRemoteItem.rootItem(account: Self.account)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("BundleSyncTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        rootItem.children = []
        keepAliveRealm = nil
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func child(_ path: String) -> MockRemoteItem? {
        var item: MockRemoteItem? = rootItem
        for component in path.split(separator: "/") {
            item = item?.children.first { $0.name == component }
        }
        return item
    }

    private var remotePath: String { Self.account.davFilesUrl + "/Test.app" }

    private func uploadNew(_ bundle: URL, _ remoteInterface: MockRemoteInterface) async -> NKError {
        await BundleSync.uploadNew(bundleAt: bundle, to: remotePath, itemIdentifier: "bundle-id", account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, progress: Progress(), log: FileProviderLogMock())
    }

    private func uploadChanges(_ bundle: URL, _ remoteInterface: MockRemoteInterface) async -> BundleSync.Outcome {
        await BundleSync.uploadChanges(bundleAt: bundle, to: remotePath, itemIdentifier: "bundle-id", account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, progress: Progress(), log: FileProviderLogMock())
    }

    func testUploadNewPlacesFolderAndManifest() async throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        remoteInterface.rejectsMoveOntoExistingName = true

        let error = await uploadNew(bundle, remoteInterface)

        XCTAssertEqual(error, .success)
        XCTAssertEqual(rootItem.children.map(\.name), ["Test.app"], "The hidden upload folder must be gone")
        XCTAssertEqual(child("Test.app/Contents/Info.plist")?.data, Data("<plist/>".utf8))
        XCTAssertNotNil(child("Test.app/Contents/Empty"))
        XCTAssertNil(child("Test.app/Contents/Frameworks/Kit.framework/Versions/Current"), "Symlinks live in the manifest only")

        let manifestData = try XCTUnwrap(child("Test.app/\(BundleManifest.fileName)")?.data)
        XCTAssertEqual(try BundleManifest.decode(manifestData), try BundleManifest.scan(bundle))
    }

    func testUploadNewReportsCollisionAndCleansUp() async throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        remoteInterface.rejectsMoveOntoExistingName = true
        let firstError = await uploadNew(bundle, remoteInterface)
        XCTAssertEqual(firstError, .success)

        let error = await uploadNew(bundle, remoteInterface)

        XCTAssertTrue(error.matchesCollisionError)
        XCTAssertEqual(rootItem.children.map(\.name), ["Test.app"])
    }

    func testUploadChangesSendsOnlyWhatChanged() async throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let firstError = await uploadNew(bundle, remoteInterface)
        XCTAssertEqual(firstError, .success)
        let kitVersion = try XCTUnwrap(child("Test.app/Contents/Frameworks/Kit.framework/Versions/A/Kit")?.versionIdentifier)

        try Data("<plist>new</plist>".utf8).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try FileManager.default.removeItem(at: bundle.appendingPathComponent("Contents/Empty"))
        let outcome = await uploadChanges(bundle, remoteInterface)

        XCTAssertEqual(outcome.error, .success)
        XCTAssertEqual(child("Test.app/Contents/Info.plist")?.data, Data("<plist>new</plist>".utf8))
        XCTAssertNil(child("Test.app/Contents/Empty"))
        XCTAssertEqual(child("Test.app/Contents/Frameworks/Kit.framework/Versions/A/Kit")?.versionIdentifier, kitVersion, "Unchanged file must not be uploaded again")
        let manifestData = try XCTUnwrap(child("Test.app/\(BundleManifest.fileName)")?.data)
        XCTAssertEqual(try BundleManifest.decode(manifestData), try BundleManifest.scan(bundle))
    }

    func testUploadChangesAdoptsPlainServerFolder() async throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let firstError = await uploadNew(bundle, remoteInterface)
        XCTAssertEqual(firstError, .success)
        // A plain folder, as synced before bundle sync: same files, no manifest.
        let app = try XCTUnwrap(child("Test.app"))
        app.children.removeAll { $0.name == BundleManifest.fileName }
        let kitVersion = try XCTUnwrap(child("Test.app/Contents/Frameworks/Kit.framework/Versions/A/Kit")?.versionIdentifier)
        let plistVersion = try XCTUnwrap(child("Test.app/Contents/Info.plist")?.versionIdentifier)

        let resources = bundle.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: resources.appendingPathComponent("New.txt"))
        let outcome = await uploadChanges(bundle, remoteInterface)

        XCTAssertEqual(outcome.error, .success)
        XCTAssertEqual(child("Test.app/Contents/Frameworks/Kit.framework/Versions/A/Kit")?.versionIdentifier, kitVersion, "Matching file must not be uploaded again")
        XCTAssertEqual(child("Test.app/Contents/Info.plist")?.versionIdentifier, plistVersion, "Matching file must not be uploaded again")
        XCTAssertEqual(child("Test.app/Contents/Resources/New.txt")?.data, Data("new".utf8))
        let manifestData = try XCTUnwrap(child("Test.app/\(BundleManifest.fileName)")?.data)
        XCTAssertEqual(try BundleManifest.decode(manifestData), try BundleManifest.scan(bundle))
    }

    private func adopt(_ bundle: URL, _ remoteInterface: MockRemoteInterface) async -> BundleSync.Outcome {
        await BundleSync.adopt(bundleAt: bundle, to: remotePath, itemIdentifier: "bundle-id", account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, progress: Progress(), log: FileProviderLogMock())
    }

    /// Every file under `Test.app` on the mock server with its content version.
    private func serverFiles() -> [String: String] {
        var result = [String: String]()
        func walk(_ item: MockRemoteItem, _ path: String) {
            for child in item.children {
                let childPath = path.isEmpty ? child.name : path + "/" + child.name
                if child.directory { walk(child, childPath) } else { result[childPath] = child.versionIdentifier }
            }
        }
        if let app = child("Test.app") { walk(app, "") }
        return result
    }

    func testEmptyLocalFolderNeverOverwritesFullServerBundle() async throws {
        let full = directory.appendingPathComponent("Full/Test.app")
        try BundleManifestTests.makeBundle(at: full)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let uploadError = await uploadNew(full, remoteInterface)
        XCTAssertEqual(uploadError, .success)
        let before = serverFiles()
        XCTAssertGreaterThan(before.count, 2)

        let empty = directory.appendingPathComponent("Test.app")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)

        let adopted = await adopt(empty, remoteInterface)
        XCTAssertEqual(adopted, BundleSync.Outcome(error: .success, serverHasMore: true), "The empty local copy must be filled from the server")
        XCTAssertEqual(serverFiles().filter { $0.key != BundleManifest.fileName }, before.filter { $0.key != BundleManifest.fileName }, "Adopting an empty folder must not change server files")
        let manifestData = try XCTUnwrap(child("Test.app/\(BundleManifest.fileName)")?.data)
        XCTAssertNotNil(try BundleManifest.decode(manifestData).entries["Contents/Info.plist"], "Manifest must still describe the server files")

        let updated = await uploadChanges(empty, remoteInterface)
        XCTAssertEqual(updated, BundleSync.Outcome(error: .success, serverHasMore: true), "An empty local bundle must be merged, then fetched again")
        XCTAssertEqual(serverFiles().filter { $0.key != BundleManifest.fileName }, before.filter { $0.key != BundleManifest.fileName })
    }

    func testEmptyLocalFolderNeverOverwritesPlainServerFolder() async throws {
        let full = directory.appendingPathComponent("Full/Test.app")
        try BundleManifestTests.makeBundle(at: full)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let uploadError = await uploadNew(full, remoteInterface)
        XCTAssertEqual(uploadError, .success)
        try XCTUnwrap(child("Test.app")).children.removeAll { $0.name == BundleManifest.fileName }
        let before = serverFiles()

        let empty = directory.appendingPathComponent("Test.app")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let updated = await uploadChanges(empty, remoteInterface)
        XCTAssertEqual(updated, BundleSync.Outcome(error: .success, serverHasMore: true))
        XCTAssertEqual(serverFiles().filter { $0.key != BundleManifest.fileName }, before, "No server file may change")
    }

    func testAdoptKeepsNewerServerFileAndUploadsLocalOnlyFile() async throws {
        let full = directory.appendingPathComponent("Full/Test.app")
        try BundleManifestTests.makeBundle(at: full)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let uploadError = await uploadNew(full, remoteInterface)
        XCTAssertEqual(uploadError, .success)
        try XCTUnwrap(child("Test.app")).children.removeAll { $0.name == BundleManifest.fileName }
        let serverPlist = try XCTUnwrap(child("Test.app/Contents/Info.plist"))
        serverPlist.data = Data("<plist>server</plist>".utf8)
        serverPlist.modificationDate = Date().addingTimeInterval(3600)

        let local = directory.appendingPathComponent("Test.app")
        try FileManager.default.createDirectory(at: local.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("<plist>old local</plist>".utf8).write(to: local.appendingPathComponent("Contents/Info.plist"))
        try Data("extra".utf8).write(to: local.appendingPathComponent("Contents/Extra.txt"))

        let outcome = await adopt(local, remoteInterface)
        XCTAssertEqual(outcome, BundleSync.Outcome(error: .success, serverHasMore: true))
        XCTAssertEqual(child("Test.app/Contents/Info.plist")?.data, Data("<plist>server</plist>".utf8), "Newer server file must win")
        XCTAssertEqual(child("Test.app/Contents/Extra.txt")?.data, Data("extra".utf8))
        XCTAssertNotNil(child("Test.app/Contents/Frameworks/Kit.framework/Versions/A/Kit"), "Server-only files stay")
    }

    func testUpdateDeletingMostServerFilesMergesInstead() async throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let frameworkResources = bundle.appendingPathComponent("Contents/Frameworks/Kit.framework/Versions/A/Resources")
        try FileManager.default.createDirectory(at: frameworkResources, withIntermediateDirectories: true)
        for index in 0 ..< 3 {
            try Data("f\(index)".utf8).write(to: frameworkResources.appendingPathComponent("F\(index).txt"))
        }
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let uploadError = await uploadNew(bundle, remoteInterface)
        XCTAssertEqual(uploadError, .success)
        let before = serverFiles().filter { $0.key != BundleManifest.fileName }
        XCTAssertEqual(before.count, 5)

        // Most of the bundle (4 of 5 files) missing locally, one file changed.
        try FileManager.default.removeItem(at: bundle.appendingPathComponent("Contents/Frameworks"))
        try Data("<plist>edited</plist>".utf8).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let outcome = await uploadChanges(bundle, remoteInterface)

        XCTAssertEqual(outcome, BundleSync.Outcome(error: .success, serverHasMore: true))
        XCTAssertEqual(Set(serverFiles().keys).subtracting([BundleManifest.fileName]), Set(before.keys), "No server file may be deleted")
        XCTAssertEqual(child("Test.app/Contents/Info.plist")?.data, Data("<plist>edited</plist>".utf8), "The edit itself still goes up")
    }

    func testUpdateDeletingFewServerFilesDeletesThem() async throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let resources = bundle.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        for index in 0 ..< 4 {
            try Data("r\(index)".utf8).write(to: resources.appendingPathComponent("R\(index).txt"))
        }
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let uploadError = await uploadNew(bundle, remoteInterface)
        XCTAssertEqual(uploadError, .success)

        try FileManager.default.removeItem(at: resources.appendingPathComponent("R0.txt"))
        let outcome = await uploadChanges(bundle, remoteInterface)

        XCTAssertEqual(outcome, BundleSync.Outcome(error: .success, serverHasMore: false))
        XCTAssertNil(child("Test.app/Contents/Resources/R0.txt"), "A normal deletion is mirrored")
        XCTAssertNotNil(child("Test.app/Contents/Resources/R1.txt"))
    }

    func testBundleItemAsksForFetchWhenServerHasMore() async throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let uploadError = await uploadNew(bundle, remoteInterface)
        XCTAssertEqual(uploadError, .success)

        for serverHasMore in [false, true] {
            let (item, error) = await Item.bundleItem(at: remotePath, parentItemIdentifier: .rootContainer, keepDownloaded: false, serverHasMore: serverHasMore, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
            XCTAssertNil(error)
            let created = try XCTUnwrap(item)
            XCTAssertEqual(created.shouldFetchContent, serverHasMore)
            XCTAssertEqual(Self.dbManager.itemMetadata(created.itemIdentifier)?.downloaded, !serverHasMore)
        }
    }

    /// An app the system sent whole is held as a package on this device, so it must stay one even though apps synced
    /// in folder mode are presented as plain folders, and even after a listing rewrote its metadata.
    func testAppSentWholeKeepsBeingPresentedAsPackage() async throws {
        UserDefaults.standard.set(true, forKey: BundleSync.enabledDefaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: BundleSync.enabledDefaultsKey) }

        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let uploadError = await uploadNew(bundle, remoteInterface)
        XCTAssertEqual(uploadError, .success)

        let (item, error) = await Item.bundleItem(at: remotePath, parentItemIdentifier: .rootContainer, keepDownloaded: false, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertNil(error)
        let created = try XCTUnwrap(item)
        XCTAssertTrue(created.contentType.conforms(to: .applicationBundle), "Got \(created.contentType)")

        let listed = try XCTUnwrap(child("Test.app")).toItemMetadata(account: Self.account)
        Self.dbManager.addItemMetadata(listed)
        let relisted = Item(metadata: listed, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, displayFileActions: false, remoteSupportsTrash: true, log: FileProviderLogMock())
        XCTAssertTrue(relisted.contentType.conforms(to: .applicationBundle), "Got \(relisted.contentType)")

        var other = listed
        other.ocId = "app-created-as-folder"
        let folderModeApp = Item(metadata: other, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, displayFileActions: false, remoteSupportsTrash: true, log: FileProviderLogMock())
        XCTAssertEqual(folderModeApp.contentType, .folder, "Other apps are still presented as folders while apps sync.")
    }

    func testRestoreDownloadedBundleRemovesManifestAndRestoresLinks() throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let manifest = try BundleManifest.scan(bundle)
        let downloaded = directory.appendingPathComponent("Downloaded.app")
        try BundleManifestTests.copyDataOnly(from: bundle, to: downloaded, manifest: manifest)
        try manifest.encoded().write(to: downloaded.appendingPathComponent(BundleManifest.fileName))

        BundleSync.restoreDownloadedBundle(at: downloaded, log: FileProviderLogMock())

        XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.appendingPathComponent(BundleManifest.fileName).path))
        XCTAssertEqual(try BundleManifest.scan(downloaded), manifest)
    }

    func testLinkIdentifierIsTheSameForComposedAndDecomposedNames() {
        let composed = "/files/user/Re\u{017E}ie.app/Contents/Frameworks/Kit.framework/Kit"
        let decomposed = composed.decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        XCTAssertEqual(BundleSync.linkOcId(remotePath: composed), BundleSync.linkOcId(remotePath: decomposed))
    }

    func testAdoptMatchesDecomposedLocalNamesAgainstComposedServerNames() async throws {
        // macOS keeps names as typed (often decomposed); Nextcloud stores and lists them composed.
        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let decomposedName = "\u{010D}esk\u{00E9}-\u{0159}e\u{010D}.txt".decomposedStringWithCanonicalMapping
        let resources = bundle.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data("text".utf8).write(to: resources.appendingPathComponent(decomposedName))
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let uploadError = await uploadNew(bundle, remoteInterface)
        XCTAssertEqual(uploadError, .success)
        let serverFile = try XCTUnwrap(child("Test.app/Contents/Resources")?.children.first { $0.name == decomposedName })
        serverFile.name = decomposedName.precomposedStringWithCanonicalMapping
        try XCTUnwrap(child("Test.app")).children.removeAll { $0.name == BundleManifest.fileName }
        let before = serverFiles()

        let outcome = await adopt(bundle, remoteInterface)

        XCTAssertEqual(outcome.error, .success)
        var after = serverFiles()
        after.removeValue(forKey: BundleManifest.fileName)
        XCTAssertEqual(after, before, "Same file under another Unicode form must not be uploaded again")
        XCTAssertEqual(child("Test.app/Contents/Resources")?.children.count, 1, "No second copy of the file")
    }

    func testProgressCountsParallelFilesAndKeepsLastUnitForManifest() {
        let progress = Progress(totalUnitCount: 301)
        let sent = BundleSync.SentBytes(progress: progress)
        sent.update("a", sent: 50)
        sent.update("b", sent: 30)
        XCTAssertEqual(progress.completedUnitCount, 80, "Files on their way count together")
        sent.update("a", sent: 20)
        XCTAssertEqual(progress.completedUnitCount, 80, "A file's count never goes back")
        sent.finish("a", size: 100)
        XCTAssertEqual(progress.completedUnitCount, 130)
        sent.finish("b", size: 200)
        XCTAssertEqual(progress.completedUnitCount, 300, "The manifest's unit stays open until it is written")
    }

    func testUploadSizeIsKnownBeforeTheUploadAndFillsAtTheEnd() async throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try BundleManifestTests.makeBundle(at: bundle)
        let early = Progress()
        BundleSync.expectUpload(of: bundle, progress: early)
        XCTAssertGreaterThan(early.totalUnitCount, 1, "Determinate before checksumming starts")

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        let progress = Progress()
        let error = await BundleSync.uploadNew(bundleAt: bundle, to: remotePath, itemIdentifier: "bundle-id", account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, progress: progress, log: FileProviderLogMock())
        XCTAssertEqual(error, .success)
        XCTAssertGreaterThan(progress.totalUnitCount, 1)
        XCTAssertEqual(progress.completedUnitCount, progress.totalUnitCount)
    }
}
