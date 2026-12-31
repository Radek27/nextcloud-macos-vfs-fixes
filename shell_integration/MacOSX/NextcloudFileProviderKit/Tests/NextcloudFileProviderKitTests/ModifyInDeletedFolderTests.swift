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

    private func moveOnServer(_ item: MockRemoteItem, to name: String) async throws {
        let (_, _, error) = await remoteInterface.move(remotePathSource: item.remotePath, remotePathDestination: rootItem.remotePath + "/" + name, account: Self.account)
        XCTAssertEqual(error, .success)
    }

    /// Bring the database up to date with a folder of the server, as a scan does.
    private func scan(_ folder: MockRemoteItem) async throws {
        let result = await Enumerator.readServerUrl(folder.remotePath, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertNil(result.error)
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

    /// The first try fails, and the one after a scan has learned the folder's new name uploads there.
    func testEditInAFolderRenamedOnTheServerIsRetriedThere() async throws {
        let outer = add("outer", to: rootItem, directory: true)
        let inner = add("inner", to: outer, directory: true)
        let file = add("a.txt", to: inner)
        let bundle = add("P.rtfd", to: inner, directory: true)
        try await moveOnServer(outer, to: "renamed")

        for (item, contents) in try [(file, editedFile()), (bundle, editedBundle())] {
            let (_, error) = try await modify(item, in: "id-inner", contents: contents)
            XCTAssertEqual(error?.domain, NSCocoaErrorDomain, item.name)
        }
        XCTAssertEqual(rootItem.children.map(\.name), ["renamed"])
        XCTAssertEqual(onServer("renamed/inner/a.txt")?.data, Data("original".utf8))

        try await scan(rootItem)
        for (item, contents) in try [(file, editedFile()), (bundle, editedBundle())] {
            let (_, error) = try await modify(item, in: "id-inner", contents: contents)
            XCTAssertNil(error, item.name)
        }
        XCTAssertEqual(onServer("renamed/inner/a.txt")?.data, edited)
        XCTAssertEqual(onServer("renamed/inner/P.rtfd/TXT.rtf")?.data, edited)
        XCTAssertEqual(rootItem.children.map(\.name), ["renamed"])
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "id-a.txt")?.serverUrl, rootItem.remotePath + "/renamed/inner")
    }

    /// A scan reads the folder the moved one left either before or after the one it is in now.
    func testEditInAFolderMovedIntoAnotherOnTheServerIsRetriedThere() async throws {
        for leftFolderFirst in [true, false] {
            rootItem.children = []
            let left = add("left", to: rootItem, directory: true)
            let target = add("target", to: rootItem, directory: true)
            let outer = add("outer", to: left, directory: true)
            let inner = add("inner", to: outer, directory: true)
            let file = add("a.txt", to: inner)
            try await moveOnServer(outer, to: "target/outer")

            let (_, error) = try await modify(file, in: "id-inner", contents: editedFile())
            XCTAssertEqual(error?.domain, NSCocoaErrorDomain)

            for folder in leftFolderFirst ? [left, target] : [target, left] {
                try await scan(folder)
            }
            let row = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: "id-a.txt"))
            XCTAssertEqual(row.serverUrl, rootItem.remotePath + "/target/outer/inner")
            XCTAssertEqual(Self.dbManager.parentItemIdentifierFromMetadata(row)?.rawValue, "id-inner")

            let (_, retryError) = try await modify(file, in: "id-inner", contents: editedFile())
            XCTAssertNil(retryError)
            XCTAssertEqual(onServer("target/outer/inner/a.txt")?.data, edited)
            XCTAssertTrue(left.children.isEmpty)
        }
    }

    /// Another folder took the place of the moved one, so the items there belong to that folder.
    func testItemsOfAFolderInThePlaceOfAMovedOneStay() async throws {
        let target = add("target", to: rootItem, directory: true)
        let folder = add("folder", to: rootItem, directory: true)
        try await moveOnServer(folder, to: "target/folder")
        let other = MockRemoteItem(
            identifier: "id-other", versionIdentifier: "v1", name: "folder", remotePath: rootItem.remotePath + "/folder", directory: true,
            account: Self.account.ncKitAccount, username: Self.account.username, userId: Self.account.id, serverUrl: Self.account.serverUrl
        )
        rootItem.children.append(other)
        other.parent = rootItem
        Self.dbManager.addItemMetadata(other.toItemMetadata(account: Self.account))
        add("b.txt", to: other)

        try await scan(target)

        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "id-b.txt")?.serverUrl, rootItem.remotePath + "/folder")
    }

    /// The file was deleted, but the folder it was in only moved.
    func testDeletedFileIsUploadedIntoItsMovedFolder() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        folder.children = []
        try await moveOnServer(folder, to: "renamed")

        let (_, error) = try await modify(file, in: "id-folder", contents: editedFile())
        XCTAssertEqual(error?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(rootItem.children.map(\.name), ["renamed"])

        // The scans must keep the row, or the system would delete the edited file.
        try await scan(rootItem)
        try await scan(folder)
        let (_, retryError) = try await modify(file, in: "id-folder", contents: editedFile())
        XCTAssertNil(retryError)
        XCTAssertEqual(onServer("renamed/a.txt")?.data, edited)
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

    // MARK: - Edits together with a rename or move

    private let root = NSFileProviderItemIdentifier.rootContainer.rawValue

    /// Reported as missing, the system would delete the edited item.
    func testEditedAndRenamedItemDeletedOnTheServerIsUploadedAgain() async throws {
        let file = add("a.txt", to: rootItem)
        let bundle = add("P.rtfd", to: rootItem, directory: true)
        rootItem.children = []

        let (item, error) = try await modify(file, in: root, named: "b.txt", contents: editedFile())
        XCTAssertNil(error)
        XCTAssertEqual(item?.filename, "b.txt")
        XCTAssertEqual(item?.itemIdentifier.rawValue, "id-a.txt")
        XCTAssertEqual(onServer("b.txt")?.data, edited)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "id-a.txt")?.fileName, "b.txt")

        let (_, bundleError) = try await modify(bundle, in: root, named: "Q.rtfd", contents: editedBundle())
        XCTAssertNil(bundleError)
        XCTAssertEqual(onServer("Q.rtfd/TXT.rtf")?.data, edited)
        XCTAssertEqual(Set(rootItem.children.map(\.name)), ["b.txt", "Q.rtfd"])
    }

    func testEditedAndMovedItemDeletedOnTheServerIsUploadedAgain() async throws {
        let target = add("target", to: rootItem, directory: true)
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        let bundle = add("P.rtfd", to: folder, directory: true)
        rootItem.children = [target]

        for (item, contents) in try [(file, editedFile()), (bundle, editedBundle())] {
            let (_, error) = try await modify(item, in: "id-folder", to: "id-target", contents: contents)
            XCTAssertNil(error, item.name)
        }
        XCTAssertEqual(onServer("target/a.txt")?.data, edited)
        XCTAssertEqual(onServer("target/P.rtfd/TXT.rtf")?.data, edited)
        XCTAssertEqual(rootItem.children.map(\.name), ["target"])
    }

    /// The server answers 409 instead of 404 when the folder is gone too.
    func testEditedAndRenamedItemIsUploadedIntoTheFoldersCreatedAgain() async throws {
        let outer = add("outer", to: rootItem, directory: true)
        let inner = add("inner", to: outer, directory: true)
        let file = add("a.txt", to: inner)
        let bundle = add("P.rtfd", to: inner, directory: true)
        rootItem.children = []

        for (item, name, contents) in try [(file, "b.txt", editedFile()), (bundle, "Q.rtfd", editedBundle())] {
            let (result, error) = try await modify(item, in: "id-inner", named: name, contents: contents)
            XCTAssertNil(error, name)
            XCTAssertEqual(result?.filename, name)
        }

        XCTAssertEqual(onServer("outer/inner/b.txt")?.data, edited)
        XCTAssertEqual(onServer("outer/inner/Q.rtfd/TXT.rtf")?.data, edited)
        XCTAssertEqual(onServer("outer/inner")?.children.count, 2)
    }

    func testEditedAndRenamedFileWithALockTokenIsUploadedIntoTheFolderCreatedAgain() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        var row = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: file.identifier))
        row.lockToken = "token"
        Self.dbManager.addItemMetadata(row)
        rootItem.children = []

        let (_, error) = try await modify(file, in: "id-folder", named: "b.txt", contents: editedFile())

        XCTAssertNil(error)
        XCTAssertEqual(onServer("folder/b.txt")?.data, edited)
    }

    /// The first try fails, and the one after a scan has learned the folder's new name renames the item there.
    func testEditAndRenameInAFolderRenamedOnTheServerAreRetriedThere() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        let bundle = add("P.rtfd", to: folder, directory: true)
        try await moveOnServer(folder, to: "renamed")

        for (item, name, contents) in try [(file, "b.txt", editedFile()), (bundle, "Q.rtfd", editedBundle())] {
            let (_, error) = try await modify(item, in: "id-folder", named: name, contents: contents)
            XCTAssertEqual(error?.domain, NSCocoaErrorDomain, name)
        }
        XCTAssertEqual(rootItem.children.map(\.name), ["renamed"])

        try await scan(rootItem)
        for (item, name, contents) in try [(file, "b.txt", editedFile()), (bundle, "Q.rtfd", editedBundle())] {
            let (_, error) = try await modify(item, in: "id-folder", named: name, contents: contents)
            XCTAssertNil(error, name)
        }
        XCTAssertEqual(rootItem.children.map(\.name), ["renamed"])
        XCTAssertEqual(Set(folder.children.map(\.name)), ["b.txt", "Q.rtfd"])
        XCTAssertEqual(onServer("renamed/b.txt")?.data, edited)
        XCTAssertEqual(onServer("renamed/Q.rtfd/TXT.rtf")?.data, edited)
    }

    func testEditAndRenameAreRetriedWhenTheFolderCannotBeCreatedAgain() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        rootItem.children = []
        remoteInterface.createFolderErrors = Array(repeating: NKError(statusCode: 423, fallbackDescription: "Locked"), count: 10)

        let (_, error) = try await modify(file, in: "id-folder", named: "b.txt", contents: editedFile())

        XCTAssertEqual(error?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "id-a.txt")?.fileName, "a.txt")
    }

    /// The system creates a missing target folder itself, as for a move without an edit, and then tries again.
    func testEditedItemMovedIntoADeletedFolderReportsTheFolder() async throws {
        let target = add("target", to: rootItem, directory: true)
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        for remaining in [[folder], []] {
            rootItem.children = remaining
            let (_, error) = try await modify(file, in: "id-folder", to: "id-target", contents: editedFile())
            XCTAssertEqual(error, missing("id-target"))
        }

        rootItem.children = [target]
        let (_, error) = try await modify(file, in: "id-folder", to: "id-target", contents: editedFile())
        XCTAssertNil(error)
        XCTAssertEqual(onServer("target/a.txt")?.data, edited)
    }

    /// With a lock token the server answers 412 instead of 404.
    func testEditedAndRenamedFileWithALockTokenIsUploadedAgain() async throws {
        let file = add("a.txt", to: rootItem)
        var row = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: file.identifier))
        row.lockToken = "token"
        Self.dbManager.addItemMetadata(row)
        rootItem.children = []

        let (_, error) = try await modify(file, in: root, named: "b.txt", contents: editedFile())

        XCTAssertNotNil(remoteInterface.lastMoveIfHeader)
        XCTAssertNil(error)
        XCTAssertEqual(onServer("b.txt")?.data, edited)
    }

    /// The first try fails, and the one after a scan has learned the new place renames the file there.
    func testEditedAndRenamedFileMovedOnTheServerIsRetriedThere() async throws {
        let target = add("target", to: rootItem, directory: true)
        let file = add("a.txt", to: rootItem)
        try await moveOnServer(file, to: "target/a.txt")

        let (_, error) = try await modify(file, in: root, named: "b.txt", contents: editedFile())
        XCTAssertEqual(error?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(rootItem.children.map(\.name), ["target"])

        try await scan(target)
        let (_, retryError) = try await modify(file, in: "id-target", named: "b.txt", contents: editedFile())
        XCTAssertNil(retryError)
        XCTAssertEqual(target.children.map(\.name), ["b.txt"])
        XCTAssertEqual(onServer("target/b.txt")?.data, edited)
    }

    /// The answer to the first move was lost, so the system repeats a move that is already done.
    func testEditedFileAlreadyRenamedOnTheServerIsUploaded() async throws {
        let file = add("a.txt", to: rootItem)
        try await moveOnServer(file, to: "b.txt")

        let (_, error) = try await modify(file, in: root, named: "b.txt", contents: editedFile())

        XCTAssertNil(error)
        XCTAssertEqual(rootItem.children.map(\.name), ["b.txt"])
        XCTAssertEqual(onServer("b.txt")?.data, edited)
    }

    func testEditedAndRenamedFileDoesNotReplaceAnotherItem() async throws {
        let file = add("a.txt", to: rootItem)
        let other = add("b.txt", to: rootItem)
        rootItem.children = [other]

        let (_, error) = try await modify(file, in: root, named: "b.txt", contents: editedFile())

        XCTAssertEqual((error as? NSFileProviderError)?.code, .filenameCollision)
        XCTAssertEqual(onServer("b.txt")?.data, Data("original".utf8))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: "id-a.txt")?.fileName, "a.txt")
    }

    func testEditAndRenameAreRetriedWhenTheSearchOrUploadFails() async throws {
        let file = add("a.txt", to: rootItem)
        rootItem.children = []
        remoteInterface.fileSearchError = NKError(statusCode: 500, fallbackDescription: "Error")
        let (_, searchError) = try await modify(file, in: root, named: "b.txt", contents: editedFile())
        XCTAssertEqual(searchError?.domain, NSCocoaErrorDomain)
        XCTAssertTrue(rootItem.children.isEmpty)

        remoteInterface.fileSearchError = nil
        remoteInterface.uploadError = NKError(statusCode: 423, fallbackDescription: "Locked")
        let (_, uploadError) = try await modify(file, in: root, named: "b.txt", contents: editedFile())
        XCTAssertEqual(uploadError?.domain, NSCocoaErrorDomain)

        // A scan between the tries must keep the row, or the system would delete the edited file.
        try await scan(rootItem)
        remoteInterface.uploadError = nil
        let (_, error) = try await modify(file, in: root, named: "b.txt", contents: editedFile())
        XCTAssertNil(error)
        XCTAssertEqual(onServer("b.txt")?.data, edited)
    }

    func testEditAndRenameAreRetriedWhenTheOldPlaceCannotBeLookedUp() async throws {
        let file = add("a.txt", to: rootItem)
        rootItem.children = []
        remoteInterface.enumerateErrorBySuffix = ["/a.txt": NKError(statusCode: 503, fallbackDescription: "Unavailable")]

        let (_, error) = try await modify(file, in: root, named: "b.txt", contents: editedFile())

        XCTAssertNotNil(error)
        XCTAssertNotEqual((error as? NSFileProviderError)?.code, .noSuchItem)
        XCTAssertNotEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertTrue(rootItem.children.isEmpty)
    }

    /// Nothing is lost without an edit, so the deletion on the server wins.
    func testRenameAloneDoesNotBringADeletedFileBack() async throws {
        let file = add("a.txt", to: rootItem)
        rootItem.children = []

        let (_, error) = try await modify(file, in: root, named: "b.txt")

        XCTAssertEqual((error as? NSFileProviderError)?.code, .noSuchItem)
        XCTAssertTrue(rootItem.children.isEmpty)
    }

    /// The first try fails, and the one after a scan has learned the folder's new name renames the item there.
    func testRenameAloneInAFolderRenamedOnTheServerIsRetriedThere() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let items = [(add("a.txt", to: folder), "b.txt"), (add("P.rtfd", to: folder, directory: true), "Q.rtfd"), (add("sub", to: folder, directory: true), "sub2")]
        try await moveOnServer(folder, to: "renamed")

        for (item, name) in items {
            let (_, error) = try await modify(item, in: "id-folder", named: name)
            XCTAssertEqual(error?.domain, NSCocoaErrorDomain, name)
        }

        try await scan(rootItem)
        for (item, name) in items {
            let (result, error) = try await modify(item, in: "id-folder", named: name)
            XCTAssertNil(error, name)
            XCTAssertEqual(result?.filename, name)
        }
        XCTAssertEqual(rootItem.children.map(\.name), ["renamed"])
        XCTAssertEqual(Set(folder.children.map(\.name)), ["b.txt", "Q.rtfd", "sub2"])
    }

    /// The folder is still there, so the server answers 404, or 412 with a lock token.
    func testRenameAloneOfAFileMovedOnTheServerIsRetriedThere() async throws {
        let target = add("target", to: rootItem, directory: true)
        for (name, lockToken) in [("a", nil), ("b", "token")] {
            let file = add(name + ".txt", to: rootItem)
            var row = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: file.identifier))
            row.lockToken = lockToken
            Self.dbManager.addItemMetadata(row)
            try await moveOnServer(file, to: "target/\(name).txt")

            let (_, error) = try await modify(file, in: root, named: name + "2.txt")
            XCTAssertEqual(error?.domain, NSCocoaErrorDomain, name)

            try await scan(target)
            let (_, retryError) = try await modify(file, in: "id-target", named: name + "2.txt")
            XCTAssertNil(retryError, name)
            XCTAssertNotNil(onServer("target/\(name)2.txt"), name)
        }
        XCTAssertEqual(rootItem.children.map(\.name), ["target"])
    }

    func testMoveOutOfAFolderRenamedOnTheServerIsRetried() async throws {
        let target = add("target", to: rootItem, directory: true)
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        try await moveOnServer(folder, to: "renamed")

        let (_, error) = try await modify(file, in: "id-folder", to: "id-target")
        XCTAssertEqual(error?.domain, NSCocoaErrorDomain)

        try await scan(rootItem)
        let (_, retryError) = try await modify(file, in: "id-folder", to: "id-target")
        XCTAssertNil(retryError)
        XCTAssertEqual(target.children.map(\.name), ["a.txt"])
        XCTAssertTrue(folder.children.isEmpty)
    }

    /// Trying again would never succeed, and nothing is lost: the next scan reports the deletion.
    func testRenameAloneInADeletedFolderIsNotRetried() async throws {
        let folder = add("folder", to: rootItem, directory: true)
        let file = add("a.txt", to: folder)
        rootItem.children = []

        let (_, error) = try await modify(file, in: "id-folder", named: "b.txt")

        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
        XCTAssertTrue(rootItem.children.isEmpty)
    }

    /// Whether the file was deleted or moved is not known then, so it must not be reported as missing.
    func testRenameAloneIsRetriedWhenTheSearchFails() async throws {
        let file = add("a.txt", to: rootItem)
        rootItem.children = []
        remoteInterface.fileSearchError = NKError(statusCode: 500, fallbackDescription: "Error")

        let (_, error) = try await modify(file, in: root, named: "b.txt")

        XCTAssertEqual(error?.domain, NSCocoaErrorDomain)
    }
}
