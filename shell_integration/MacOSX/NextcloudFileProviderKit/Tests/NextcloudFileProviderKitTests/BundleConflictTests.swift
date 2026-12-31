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

/// A bundle edited on the Mac while it also changed on the server.
final class BundleConflictTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    static let dbManager = FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    private final class Template: NSObject, NSFileProviderItem {
        let itemIdentifier = NSFileProviderItemIdentifier(UUID().uuidString)
        let parentItemIdentifier: NSFileProviderItemIdentifier
        let filename: String
        let contentType: UTType
        let fileSystemFlags: NSFileProviderFileSystemFlags = [.userReadable, .userWritable]
        var capabilities: NSFileProviderItemCapabilities { [] }

        init(_ filename: String, parent: NSFileProviderItemIdentifier = .rootContainer, type: UTType) {
            self.filename = filename
            parentItemIdentifier = parent
            contentType = type
        }
    }

    private var keepAliveRealm: Realm?
    private var rootItem: MockRemoteItem!
    private var remoteInterface: MockRemoteInterface!
    private var directory: URL!
    private var note: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = Self.dbManager
        Realm.Configuration.defaultConfiguration.inMemoryIdentifier = name
        keepAliveRealm = Self.dbManager.ncDatabase()
        rootItem = MockRemoteItem.rootItem(account: Self.account)
        remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem, rootTrashItem: MockRemoteItem.rootTrashItem(account: Self.account))
        remoteInterface.enforcesUploadPreconditions = true
        remoteInterface.rejectsMoveOntoExistingName = true
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("BundleConflictTests-\(UUID().uuidString)")
        note = directory.appendingPathComponent("Note.rtfd")
        try FileManager.default.createDirectory(at: note, withIntermediateDirectories: true)
        for file in ["a.txt", "b.txt"] {
            try Data("original".utf8).write(to: note.appendingPathComponent(file))
        }
        UserDefaults.standard.set(true, forKey: BundleSync.enabledDefaultsKey)
        FolderModeManifestWriter.delay = .seconds(600)
    }

    override func tearDown() async throws {
        await FolderModeManifestWriter.shared.flush()
        await FolderModeManifestCache.shared.forgetAll()
        UserDefaults.standard.removeObject(forKey: BundleSync.enabledDefaultsKey)
        rootItem.children = []
        keepAliveRealm = nil
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func child(_ path: String) -> MockRemoteItem? {
        var item: MockRemoteItem? = rootItem
        for component in path.split(separator: "/") {
            item = item?.children.first { $0.name == component }
        }
        return item
    }

    private func text(_ path: String) -> String? {
        child(path)?.data.map { String(decoding: $0, as: UTF8.self) }
    }

    private var copies: [String] {
        rootItem.children.map(\.name).filter { $0.contains("(conflict from Mac ") }.sorted()
    }

    private func create(_ template: Template, contents: URL? = nil) async throws -> Item {
        let (item, error) = await Item.create(basedOn: template, contents: contents, account: Self.account, remoteInterface: remoteInterface, progress: Progress(), dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertNil(error)
        return try XCTUnwrap(item)
    }

    /// The note as uploaded by this Mac, with the folder's etag "v1".
    private func createNote() async throws -> Item {
        let created = try await create(Template("Note.rtfd", type: .rtfd), contents: note)
        try XCTUnwrap(child("Note.rtfd")).versionIdentifier = "v1"
        var row = created.metadata
        row.etag = "v1"
        row.fileProviderContentVersion = "v1"
        Self.dbManager.addItemMetadata(row)
        return item(row)
    }

    private func item(_ metadata: SendableItemMetadata) -> Item {
        Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
    }

    private func editLocally(_ file: String, _ text: String) throws {
        try Data(text.utf8).write(to: note.appendingPathComponent(file))
    }

    /// Change a file through the web interface, which knows nothing of the manifest.
    private func editOnServer(_ file: String, _ text: String, etag: String = "v2") throws {
        let remote = try XCTUnwrap(child("Note.rtfd/" + file))
        remote.data = Data(text.utf8)
        remote.modificationDate = Date(timeIntervalSince1970: 1_900_000_000)
        remote.versionIdentifier = etag
        try XCTUnwrap(child("Note.rtfd")).versionIdentifier = etag
    }

    /// Change a file the way another Mac does: with its manifest.
    private func editOnOtherMac(_ file: String, _ text: String) throws {
        let other = directory.appendingPathComponent("Other.rtfd")
        try? FileManager.default.removeItem(at: other)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt"] {
            try XCTUnwrap(child("Note.rtfd/" + name)?.data).write(to: other.appendingPathComponent(name))
        }
        try Data(text.utf8).write(to: other.appendingPathComponent(file))
        try editOnServer(file, text)
        try XCTUnwrap(child("Note.rtfd/" + BundleManifest.fileName)).data = BundleManifest.scan(other).encoded()
    }

    private func save(_ item: Item, base: String? = nil) async -> (Item?, Error?) {
        let version = base.map { Data($0.utf8) } ?? item.itemVersion.contentVersion
        return await item.modify(
            itemTarget: item,
            baseVersion: NSFileProviderItemVersion(contentVersion: version, metadataVersion: version),
            changedFields: [.contents, .contentModificationDate],
            contents: note,
            dbManager: Self.dbManager
        )
    }

    // MARK: - Packages uploaded whole

    func testEditWithoutConflictIsUploaded() async throws {
        let item = try await createNote()
        try editLocally("a.txt", "Mac")

        let (result, error) = await save(item)

        XCTAssertNil(error)
        XCTAssertEqual(result?.shouldFetchContent, false)
        XCTAssertEqual(text("Note.rtfd/a.txt"), "Mac")
        XCTAssertEqual(copies, [])
    }

    /// The system never repeats an upload refused with `cannotSynchronize`.
    func testUploadIsRetriedWhileTheServerHasAFileLocked() async throws {
        let item = try await createNote()
        try editLocally("a.txt", "Mac")
        remoteInterface.uploadInterceptor = { _ in NKError(statusCode: 423, fallbackDescription: "Locked") }

        let (_, error) = await save(item)
        XCTAssertEqual((error as NSError?)?.domain, NSCocoaErrorDomain)

        remoteInterface.uploadInterceptor = nil
        let (_, retryError) = await save(item)
        XCTAssertNil(retryError)
        XCTAssertEqual(text("Note.rtfd/a.txt"), "Mac")
        XCTAssertEqual(copies, [])
    }

    func testConflictCopyIsRetriedWhileTheServerHasItLocked() async throws {
        let item = try await createNote()
        try editOnServer("a.txt", "server")
        try editLocally("a.txt", "Mac")
        remoteInterface.uploadInterceptor = { _ in NKError(statusCode: 423, fallbackDescription: "Locked") }

        let (_, error) = await save(item)
        XCTAssertEqual((error as NSError?)?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(copies, [])

        remoteInterface.uploadInterceptor = nil
        let (_, retryError) = await save(item)
        XCTAssertNil(retryError)
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(text("Note.rtfd/a.txt"), "server")
    }

    func testSameFileEditedOnBothSidesKeepsBoth() async throws {
        let item = try await createNote()
        try editOnServer("a.txt", "server")
        try editLocally("a.txt", "Mac")

        let (result, error) = await save(item)

        XCTAssertNil(error)
        XCTAssertEqual(text("Note.rtfd/a.txt"), "server")
        XCTAssertEqual(copies.count, 1)
        let copy = try XCTUnwrap(copies.first)
        XCTAssertTrue(copy.hasSuffix(".rtfd"))
        XCTAssertEqual(text(copy + "/a.txt"), "Mac")
        XCTAssertEqual(text(copy + "/b.txt"), "original")
        XCTAssertEqual(result?.itemIdentifier, item.itemIdentifier)
        XCTAssertEqual(result?.shouldFetchContent, true, "The system has to fetch the server's version.")
        XCTAssertEqual(result?.itemVersion.contentVersion, Data("v2#conflict".utf8))
    }

    /// Same size, so only the content tells.
    func testServerEditOfTheSameSizeIsNoticed() async throws {
        let item = try await createNote()
        try editOnServer("b.txt", "ORIGINAL")
        try editLocally("a.txt", "Mac")

        let (_, error) = await save(item)

        XCTAssertNil(error)
        XCTAssertEqual(text("Note.rtfd/b.txt"), "ORIGINAL")
        XCTAssertEqual(copies.count, 1)
    }

    func testEditOfAnotherMacIsNotReverted() async throws {
        let item = try await createNote()
        try editOnOtherMac("b.txt", "other Mac")
        try editLocally("a.txt", "Mac")

        let (result, error) = await save(item)

        XCTAssertNil(error)
        XCTAssertEqual(text("Note.rtfd/b.txt"), "other Mac")
        XCTAssertEqual(text("Note.rtfd/a.txt"), "original")
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(result?.shouldFetchContent, true)
    }

    func testNewEtagWithoutAnEditIsNoConflict() async throws {
        let item = try await createNote()
        try XCTUnwrap(child("Note.rtfd")).versionIdentifier = "v2"
        // Also when only the date of a file changed.
        try XCTUnwrap(child("Note.rtfd/b.txt")).modificationDate = Date(timeIntervalSince1970: 1_900_000_000)
        try editLocally("a.txt", "Mac")

        let (result, error) = await save(item)

        XCTAssertNil(error)
        XCTAssertEqual(result?.shouldFetchContent, false)
        XCTAssertEqual(text("Note.rtfd/a.txt"), "Mac")
        XCTAssertEqual(copies, [])
    }

    func testUnchangedLocalBundleTakesTheServersEdit() async throws {
        let item = try await createNote()
        try editOnServer("a.txt", "server")

        let (result, error) = await save(item)

        XCTAssertNil(error)
        XCTAssertEqual(result?.shouldFetchContent, true)
        XCTAssertEqual(text("Note.rtfd/a.txt"), "server")
        XCTAssertEqual(copies, [])
    }

    func testRetryOfAnUploadThatStoppedHalfwayIsNoConflict() async throws {
        let item = try await createNote()
        try editLocally("a.txt", "Mac")
        try editLocally("b.txt", "Mac too")
        remoteInterface.uploadInterceptor = { $0.hasSuffix("/" + BundleManifest.fileName) ? NKError(statusCode: 503, fallbackDescription: "") : nil }
        let (_, firstError) = await save(item)
        XCTAssertNotNil(firstError)
        remoteInterface.uploadInterceptor = nil
        XCTAssertEqual(text("Note.rtfd/a.txt"), "Mac")
        try XCTUnwrap(child("Note.rtfd")).versionIdentifier = "v2"

        try editLocally("b.txt", "Mac once more")
        try editLocally("a.txt", "Mac")
        let (result, error) = await save(item)

        // b.txt on the server is neither the version the edit is based on nor the one here, so both are kept.
        XCTAssertNil(error)
        XCTAssertEqual(result?.shouldFetchContent, true)
        XCTAssertEqual(copies.count, 1)

        // Without another edit in between there is nothing to keep.
        try editLocally("b.txt", "Mac too")
        let (again, againError) = await save(item)
        XCTAssertNil(againError)
        XCTAssertEqual(again?.shouldFetchContent, false)
        XCTAssertEqual(copies.count, 1)
    }

    func testRetryFindsItsOwnCopy() async throws {
        let item = try await createNote()
        try editOnServer("a.txt", "server")
        try editLocally("a.txt", "Mac")

        _ = await save(item)
        let (result, error) = await save(item)

        XCTAssertNil(error)
        XCTAssertEqual(result?.shouldFetchContent, true)
        XCTAssertEqual(copies.count, 1)
    }

    func testFailedCopyLeavesTheEditForARetry() async throws {
        let item = try await createNote()
        try editOnServer("a.txt", "server")
        try editLocally("a.txt", "Mac")
        remoteInterface.uploadInterceptor = { _ in NKError(statusCode: 503, fallbackDescription: "") }

        let (result, error) = await save(item)

        XCTAssertNil(result)
        XCTAssertNotNil(error)
        XCTAssertEqual(text("Note.rtfd/a.txt"), "server")
        XCTAssertEqual(copies, [])
    }

    func testSecondEditBeforeTheFetchMakesAnotherCopy() async throws {
        let item = try await createNote()
        try editOnServer("a.txt", "server")
        try editLocally("a.txt", "Mac")
        let (first, _) = await save(item)
        let conflicted = try XCTUnwrap(first)

        try editLocally("a.txt", "Mac again")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: note.appendingPathComponent("a.txt").path)
        let (second, error) = await save(conflicted)

        XCTAssertNil(error)
        XCTAssertEqual(second?.shouldFetchContent, true)
        XCTAssertEqual(text("Note.rtfd/a.txt"), "server")
        XCTAssertEqual(Set(copies.map { text($0 + "/a.txt") }), ["Mac", "Mac again"])
    }

    /// The other Mac's version is downloaded, then the etag changes without an edit.
    func testFetchedVersionIsTheNewBase() async throws {
        let item = try await createNote()
        try editOnOtherMac("b.txt", "other Mac")
        try editLocally("a.txt", "Mac")
        let (conflicted, _) = await save(item)

        let (url, fetched, fetchError) = try await XCTUnwrap(conflicted).fetchContents(dbManager: Self.dbManager)
        defer { url.map { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertNil(fetchError)
        let fetchedItem = try XCTUnwrap(fetched)
        XCTAssertEqual(fetchedItem.itemVersion.contentVersion, Data("v2".utf8))

        try XCTUnwrap(child("Note.rtfd")).versionIdentifier = "v3"
        try editLocally("a.txt", "Mac after the fetch")
        try editLocally("b.txt", "other Mac")
        let (result, error) = await save(fetchedItem)

        XCTAssertNil(error)
        XCTAssertEqual(result?.shouldFetchContent, false)
        XCTAssertEqual(text("Note.rtfd/a.txt"), "Mac after the fetch")
        XCTAssertEqual(copies.count, 1)
    }

    func testDownloadedManifestCountsOnlyForItsVersion() {
        Self.dbManager.recordBundleManifestDownloaded(ocId: "x", fingerprint: "down", contentVersion: "v2")
        XCTAssertEqual(Self.dbManager.knownBundleManifests(ocId: "x", contentVersion: "v1"), [])
        XCTAssertEqual(Self.dbManager.knownBundleManifests(ocId: "x", contentVersion: "v2"), ["down"])
        Self.dbManager.recordBundleManifestUploadStarted(ocId: "x", fingerprint: "up")
        XCTAssertEqual(Self.dbManager.knownBundleManifests(ocId: "x", contentVersion: "v1"), ["up"])
        Self.dbManager.moveBundleBase(from: "x", to: nil)
        XCTAssertEqual(Self.dbManager.knownBundleManifests(ocId: "x", contentVersion: "v2"), [])
    }

    // MARK: - Files of folders

    /// `x.txt` in a package or app held as a plain folder, edited on both sides.
    private func editInPlainFolder(named folderName: String) async throws -> Item? {
        let folder = try await create(Template(folderName, type: .folder))
        let file = directory.appendingPathComponent("x.txt")
        try Data("original".utf8).write(to: file)
        let created = try await create(Template("x.txt", parent: folder.itemIdentifier, type: .plainText), contents: file)
        let remote = try XCTUnwrap(child(folderName + "/x.txt"))
        remote.data = Data("server".utf8)
        remote.versionIdentifier = "changed"

        try Data("Mac".utf8).write(to: file)
        let (result, error) = await created.modify(
            itemTarget: created, baseVersion: created.itemVersion, changedFields: [.contents, .contentModificationDate],
            contents: file, dbManager: Self.dbManager
        )
        XCTAssertNil(error)
        return result
    }

    func testFileOfAPackageHeldAsFolderGetsItsCopyNextToThePackage() async throws {
        let result = try await editInPlainFolder(named: "Show.rtfd")

        XCTAssertEqual(result?.shouldFetchContent, true)
        XCTAssertEqual(text("Show.rtfd/x.txt"), "server")
        XCTAssertEqual(copies.count, 1)
        let copy = try XCTUnwrap(copies.first)
        XCTAssertTrue(copy.hasPrefix("Show.rtfd - x (conflict from Mac "), copy)
        XCTAssertEqual(text(copy), "Mac")
        XCTAssertFalse(try XCTUnwrap(child("Show.rtfd")).children.contains { $0.name.contains("conflict") })
    }

    func testLastWriterWinsInsideAnApp() async throws {
        let result = try await editInPlainFolder(named: "Test.app")

        XCTAssertEqual(result?.shouldFetchContent, false)
        XCTAssertEqual(text("Test.app/x.txt"), "Mac")
        XCTAssertEqual(copies, [])
    }
}
