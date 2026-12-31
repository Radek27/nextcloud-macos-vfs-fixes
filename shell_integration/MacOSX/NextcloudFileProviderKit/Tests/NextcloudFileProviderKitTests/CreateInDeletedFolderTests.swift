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

/// Items created in a folder that was just deleted on the server. The system creates the folder again, and then the
/// item, only if it is told that the parent does not exist.
final class CreateInDeletedFolderTests: NextcloudFileProviderKitTestCase {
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
        remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("CreateInDeletedFolderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Known to the database, but not on the server.
        var parent = SendableItemMetadata(ocId: "parent-id", fileName: "parent", account: Self.account)
        parent.directory = true
        parent.serverUrl = Self.account.davFilesUrl
        parent.uploaded = true
        Self.dbManager.addItemMetadata(parent)
    }

    override func tearDownWithError() throws {
        rootItem.children = []
        keepAliveRealm = nil
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private final class Template: NSObject, NSFileProviderItem {
        let itemIdentifier = NSFileProviderItemIdentifier("template-id")
        let parentItemIdentifier: NSFileProviderItemIdentifier
        let filename: String
        let contentType: UTType

        init(_ filename: String, _ contentType: UTType, parent: NSFileProviderItemIdentifier) {
            self.filename = filename
            self.contentType = contentType
            parentItemIdentifier = parent
        }
    }

    private func createError(_ filename: String, _ type: UTType, contents: URL? = nil, parent: String = "parent-id") async -> NSError? {
        let (item, error) = await Item.create(
            basedOn: Template(filename, type, parent: NSFileProviderItemIdentifier(parent)),
            contents: contents,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(item)
        return error as NSError?
    }

    private func assertMissing(_ error: NSError?, parent: String = "parent-id", line: UInt = #line) {
        XCTAssertEqual(error, NSError.fileProviderErrorForNonExistentItem(withIdentifier: NSFileProviderItemIdentifier(parent)) as NSError, line: line)
    }

    private func makeFile() throws -> URL {
        let file = directory.appendingPathComponent("new.txt")
        try Data("new".utf8).write(to: file)
        return file
    }

    func testFolder() async {
        await assertMissing(createError("sub", .folder))
    }

    func testFile() async throws {
        try await assertMissing(createError("new.txt", .plainText, contents: makeFile()))
    }

    func testBundle() async throws {
        UserDefaults.standard.set(true, forKey: BundleSync.enabledDefaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: BundleSync.enabledDefaultsKey) }
        let bundle = directory.appendingPathComponent("P.rtfd")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data("text".utf8).write(to: bundle.appendingPathComponent("TXT.rtf"))

        await assertMissing(createError("P.rtfd", .rtfd, contents: bundle))
    }

    /// The deletion was already noticed, so the folder's row is gone.
    func testParentNoLongerInDatabase() async throws {
        try await assertMissing(createError("new.txt", .plainText, contents: makeFile(), parent: "gone-id"), parent: "gone-id")
        await assertMissing(createError("sub", .folder, parent: "gone-id"), parent: "gone-id")
    }

    /// 409 has other causes as well. With the parent still there, creating it again would lead nowhere.
    func testConflictWithExistingParentIsNotReportedAsMissingParent() async throws {
        let (_, _, _, folderError) = await remoteInterface.createFolder(remotePath: Self.account.davFilesUrl + "/parent", account: Self.account)
        XCTAssertEqual(folderError, .success)
        remoteInterface.uploadError = NKError(statusCode: 409, fallbackDescription: "Conflict")

        let error = try await createError("new.txt", .plainText, contents: makeFile())
        XCTAssertEqual((error as? NSFileProviderError)?.code, .cannotSynchronize)
    }

    /// Without an answer about the parent, the error must be one the system retries.
    func testUnreachableServerWhileLookingUpParent() async {
        remoteInterface.enumerateErrorBySuffix = ["/parent": NKError(statusCode: 503, fallbackDescription: "Unavailable")]

        let error = await createError("sub", .folder)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
    }
}
