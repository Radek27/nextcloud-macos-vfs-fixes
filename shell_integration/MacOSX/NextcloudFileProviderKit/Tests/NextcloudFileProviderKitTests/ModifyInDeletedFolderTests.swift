//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import RealmSwift
import TestInterface
import XCTest

/// Items moved into, or edited in, a folder that was just deleted on the server. A move is repeated by the system after
/// it created the folder again. For an edit the extension has to do that itself.
final class ModifyInDeletedFolderTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    static let dbManager = FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    private let edited = Data("edited on the Mac".utf8)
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
        remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enforcesUploadPreconditions = true
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ModifyInDeletedFolderTests-\(UUID().uuidString)")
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

    // MARK: - Helpers

    /// An item on the server that is synced to this Mac.
    @discardableResult
    private func add(_ name: String, to parent: MockRemoteItem, directory: Bool = false) -> MockRemoteItem {
        let item = MockRemoteItem(
            identifier: "id-" + name,
            versionIdentifier: "v1",
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: directory,
            data: directory ? nil : Data("original".utf8),
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        parent.children.append(item)
        item.parent = parent
        var metadata = item.toItemMetadata(account: Self.account)
        metadata.uploaded = true
        metadata.downloaded = true
        if directory {
            // What a server reports, from which a bundle is recognised by its name.
            metadata.contentType = "httpd/unix-directory"
        }
        Self.dbManager.addItemMetadata(metadata)
        return item
    }

    private func modify(
        _ remote: MockRemoteItem, in parent: String, to newParent: String? = nil, named newName: String? = nil,
        contents: URL? = nil
    ) async throws -> (Item?, NSError?) {
        let metadata = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: remote.identifier))
        func item(_ metadata: SendableItemMetadata, _ parent: String) -> Item {
            Item(metadata: metadata, parentItemIdentifier: NSFileProviderItemIdentifier(parent), account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
        }
        var target = metadata
        target.fileName = newName ?? metadata.fileName
        var fields = NSFileProviderItemFields()
        if newParent != nil { fields.insert(.parentItemIdentifier) }
        if newName != nil { fields.insert(.filename) }
        if contents != nil { fields.insert(.contents) }
        let (result, error) = await item(metadata, parent).modify(
            itemTarget: item(target, newParent ?? parent),
            baseVersion: NSFileProviderItemVersion(contentVersion: Data("v1".utf8), metadataVersion: Data("v1".utf8)),
            changedFields: fields,
            contents: contents,
            dbManager: Self.dbManager
        )
        return (result, error as NSError?)
    }

    private func editedFile() throws -> URL {
        let file = directory.appendingPathComponent("edited")
        try edited.write(to: file)
        return file
    }

    private func editedBundle() throws -> URL {
        let bundle = directory.appendingPathComponent("P.rtfd")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try edited.write(to: bundle.appendingPathComponent("TXT.rtf"))
        return bundle
    }

    private func onServer(_ path: String) -> MockRemoteItem? {
        path.split(separator: "/").reduce(rootItem) { item, name in item?.children.first { $0.name == name } }
    }

    private func missing(_ identifier: String) -> NSError {
        NSError.fileProviderErrorForNonExistentItem(withIdentifier: NSFileProviderItemIdentifier(identifier)) as NSError
    }

    // MARK: - Moves

    func testMoveReportsTheMissingFolder() async throws {
        let target = add("target", to: rootItem, directory: true)
        let items = [add("a.txt", to: rootItem), add("sub", to: rootItem, directory: true), add("P.rtfd", to: rootItem, directory: true)]
        rootItem.children.removeAll { $0 === target }

        for item in items {
            let (result, error) = try await modify(item, in: NSFileProviderItemIdentifier.rootContainer.rawValue, to: "id-target")
            XCTAssertNil(result, item.name)
            XCTAssertEqual(error, missing("id-target"), item.name)
            XCTAssertNotNil(onServer(item.name))
        }
    }

    func testMoveToAFolderNoLongerInTheDatabase() async throws {
        let (_, error) = try await modify(add("a.txt", to: rootItem), in: NSFileProviderItemIdentifier.rootContainer.rawValue, to: "gone-id")
        XCTAssertEqual(error, missing("gone-id"))
    }

    func testMoveIsRetriedWhenTheFolderCannotBeLookedUp() async throws {
        let target = add("target", to: rootItem, directory: true)
        let file = add("a.txt", to: rootItem)
        rootItem.children.removeAll { $0 === target }
        remoteInterface.enumerateErrorBySuffix = ["/target": NKError(statusCode: 503, fallbackDescription: "Unavailable")]

        let (_, error) = try await modify(file, in: NSFileProviderItemIdentifier.rootContainer.rawValue, to: "id-target")
        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
    }

    /// The system cannot help a rename in a deleted folder by creating that again, as the item is gone with it.
    func testRenameDoesNotReportTheFolder() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        rootItem.children = []

        let (_, error) = try await modify(file, in: "id-folder", named: "b.txt")
        XCTAssertNotNil(error)
        XCTAssertNotEqual(error, missing("id-folder"))
    }

    // MARK: - Edits

    func testEditedFileIsUploadedIntoTheFoldersCreatedAgain() async throws {
        let outer = add("outer", to: rootItem, directory: true)
        let inner = add("inner", to: outer, directory: true)
        let file = add("a.txt", to: inner)
        rootItem.children = []

        let (item, error) = try await modify(file, in: "id-inner", contents: editedFile())

        XCTAssertNil(error)
        XCTAssertEqual(item?.itemIdentifier.rawValue, "id-a.txt")
        XCTAssertEqual(onServer("outer/inner/a.txt")?.data, edited)
        XCTAssertEqual(remoteInterface.uploadCalls.last?.headers, ["If-None-Match": "*"])
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "id-a.txt")?.status, Status.normal.rawValue)
    }

    func testEditedBundleIsUploadedIntoTheFolderCreatedAgain() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let bundle = add("P.rtfd", to: folder, directory: true)
        rootItem.children = []

        let (item, error) = try await modify(bundle, in: "id-folder", contents: editedBundle())

        XCTAssertNil(error)
        XCTAssertNotNil(item)
        XCTAssertEqual(onServer("folder/P.rtfd/TXT.rtf")?.data, edited)
    }

    /// Reported as missing, the system would delete the edited bundle.
    func testEditedBundleDeletedAloneIsUploadedAgain() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let bundle = add("P.rtfd", to: folder, directory: true)
        folder.children = []

        let (_, error) = try await modify(bundle, in: "id-folder", contents: editedBundle())

        XCTAssertNil(error)
        XCTAssertEqual(onServer("folder/P.rtfd/TXT.rtf")?.data, edited)
    }

    func testFolderRenamedOnTheServerIsNotCreatedAgain() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        let bundle = add("P.rtfd", to: folder, directory: true)
        let (_, _, moveError) = await remoteInterface.move(remotePathSource: folder.remotePath, remotePathDestination: rootItem.remotePath + "/renamed", account: Self.account)
        XCTAssertEqual(moveError, .success)

        let (_, fileError) = try await modify(file, in: "id-folder", contents: editedFile())
        let (_, bundleError) = try await modify(bundle, in: "id-folder", contents: editedBundle())

        XCTAssertEqual((fileError as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertEqual((bundleError as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertEqual(rootItem.children.map(\.name), ["renamed"])
    }

    /// The file was deleted, but the folder it was in only moved.
    func testMovedFolderOfADeletedFileIsNotCreatedAgain() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        folder.children = []
        _ = await remoteInterface.move(remotePathSource: folder.remotePath, remotePathDestination: rootItem.remotePath + "/renamed", account: Self.account)

        let (_, error) = try await modify(file, in: "id-folder", contents: editedFile())

        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertEqual(rootItem.children.map(\.name), ["renamed"])
    }

    /// Two edited files create their folder at the same time, and the server refuses both.
    func testFolderLockedForAMomentIsCreatedAgain() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        rootItem.children = []
        let locked = NKError(statusCode: 423, fallbackDescription: "Locked")
        remoteInterface.createFolderErrors = [locked, locked]

        let (_, error) = try await modify(file, in: "id-folder", contents: editedFile())

        XCTAssertNil(error)
        XCTAssertEqual(onServer("folder/a.txt")?.data, edited)
    }

    func testEditIsRetriedWhenTheFolderStaysLocked() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        rootItem.children = []
        remoteInterface.createFolderErrors = Array(repeating: NKError(statusCode: 423, fallbackDescription: "Locked"), count: 10)

        let (_, error) = try await modify(file, in: "id-folder", contents: editedFile())

        XCTAssertEqual(error?.domain, NSCocoaErrorDomain)
        XCTAssertTrue(rootItem.children.isEmpty)
    }

    func testEditIsRetriedWhenTheSearchFails() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        rootItem.children = []
        remoteInterface.fileSearchError = NKError(statusCode: 500, fallbackDescription: "Error")

        let (_, error) = try await modify(file, in: "id-folder", contents: editedFile())

        XCTAssertEqual(error?.domain, NSCocoaErrorDomain)
        XCTAssertTrue(rootItem.children.isEmpty)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "id-a.txt")?.status, Status.uploadError.rawValue)

        remoteInterface.fileSearchError = nil
        let (_, retryError) = try await modify(file, in: "id-folder", contents: editedFile())
        XCTAssertNil(retryError)
        XCTAssertEqual(onServer("folder/a.txt")?.data, edited)
    }
}
