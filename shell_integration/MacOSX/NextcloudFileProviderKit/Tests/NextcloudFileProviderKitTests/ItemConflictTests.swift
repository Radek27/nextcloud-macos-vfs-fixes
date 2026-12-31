//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import RealmSwift
import TestInterface
import XCTest

/// A file edited on the Mac while it also changed on the server.
final class ItemConflictTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    static let dbManager = FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    let original = Data("original".utf8)
    let macEdit = Data("edited on the Mac".utf8)
    let serverEdit = Data("edited on the server, longer".utf8)
    let editDate = Date(timeIntervalSince1970: 1_800_000_000)

    var rootItem: MockRemoteItem!
    var remoteItem: MockRemoteItem!
    var remoteInterface: MockRemoteInterface!
    var editedFile: URL!
    /// An in-memory database is emptied as soon as no instance of it is open.
    private var keepAliveRealm: Realm?

    override func setUp() async throws {
        try await super.setUp()
        Realm.Configuration.defaultConfiguration.inMemoryIdentifier = name
        keepAliveRealm = Self.dbManager.ncDatabase()

        rootItem = MockRemoteItem.rootItem(account: Self.account)
        remoteItem = makeRemoteItem(name: "report.txt", in: rootItem)
        remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enforcesUploadPreconditions = true

        editedFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try macEdit.write(to: editedFile)
    }

    override func tearDown() async throws {
        keepAliveRealm = nil
        try? FileManager.default.removeItem(at: editedFile)
        try await super.tearDown()
    }

    private func makeRemoteItem(name: String, in parent: MockRemoteItem, directory: Bool = false) -> MockRemoteItem {
        let item = MockRemoteItem(
            identifier: "id-" + name,
            versionIdentifier: "v1",
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: directory,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            data: directory ? nil : original,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        parent.children.append(item)
        item.parent = parent
        return item
    }

    /// The row of a synced, downloaded item.
    private func addRow(for remote: MockRemoteItem) -> SendableItemMetadata {
        var metadata = remote.toItemMetadata(account: Self.account)
        metadata.uploaded = true
        metadata.downloaded = true
        Self.dbManager.addItemMetadata(metadata)
        return metadata
    }

    private func changeOnServer(_ remote: MockRemoteItem, to data: Data, etag: String = "v2") {
        remote.data = data
        remote.versionIdentifier = etag
        remote.modificationDate = Date(timeIntervalSince1970: 1_750_000_000)
    }

    private func edit(
        _ metadata: SendableItemMetadata, base: String? = "v1", chunkSize: Int? = nil, date: Date? = nil,
        options: NSFileProviderModifyItemOptions = []
    ) async -> (Item?, Error?) {
        func makeItem() -> Item {
            Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
        }
        var targetMetadata = metadata
        targetMetadata.date = date ?? editDate
        targetMetadata.size = Int64(macEdit.count)
        let target = Item(metadata: targetMetadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
        let baseVersion = base.map { NSFileProviderItemVersion(contentVersion: Data($0.utf8), metadataVersion: Data($0.utf8)) }
        return await makeItem().modify(
            itemTarget: target,
            baseVersion: baseVersion ?? NSFileProviderItemVersion(),
            changedFields: [.contents, .contentModificationDate],
            contents: editedFile,
            options: options,
            forcedChunkSize: chunkSize,
            dbManager: Self.dbManager
        )
    }

    private var copies: [MockRemoteItem] {
        rootItem.children.filter { $0.name.contains("(conflict from Mac ") }
    }

    func testEditWithoutConflictIsUploaded() async throws {
        let (item, error) = await edit(addRow(for: remoteItem))

        XCTAssertNil(error)
        XCTAssertEqual(item?.shouldFetchContent, false)
        XCTAssertEqual(remoteItem.data, macEdit)
        XCTAssertEqual(rootItem.children.count, 1)
        XCTAssertEqual(remoteInterface.uploadCalls.map { $0.headers["If-Match"] }, ["\"v1\""])
    }

    func testUnseenServerEditIsNotOverwritten() async throws {
        let metadata = addRow(for: remoteItem)
        changeOnServer(remoteItem, to: serverEdit)

        let (item, error) = await edit(metadata)

        XCTAssertNil(error)
        XCTAssertEqual(remoteItem.data, serverEdit)
        XCTAssertEqual(copies.map(\.data), [macEdit])
        XCTAssertTrue(copies.first?.name.hasSuffix(".txt") == true)

        let result = try XCTUnwrap(item)
        XCTAssertEqual(result.itemIdentifier.rawValue, metadata.ocId)
        XCTAssertTrue(result.shouldFetchContent, "The system has to fetch the server's version.")
        let row = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: metadata.ocId))
        XCTAssertEqual(row.etag, "v2")
        XCTAssertEqual(row.size, Int64(serverEdit.count))
        XCTAssertEqual(row.status, Status.normal.rawValue)
        XCTAssertNotEqual(result.itemVersion.contentVersion, Data("v2".utf8), "The Mac does not have the server's content yet.")
    }

    /// The enumeration already stored the new etag, but the system did not fetch the content before the edit.
    func testServerEditKnownToTheDatabaseIsNotOverwritten() async throws {
        changeOnServer(remoteItem, to: serverEdit)
        let metadata = addRow(for: remoteItem)

        let (_, error) = await edit(metadata, base: "v1")

        XCTAssertNil(error)
        XCTAssertEqual(remoteItem.data, serverEdit)
        XCTAssertEqual(copies.map(\.data), [macEdit])
    }

    func testChunkedUploadDoesNotOverwriteServerEdit() async throws {
        let metadata = addRow(for: remoteItem)
        changeOnServer(remoteItem, to: serverEdit)

        let (item, error) = await edit(metadata, chunkSize: 5)

        XCTAssertNil(error)
        XCTAssertEqual(item?.shouldFetchContent, true)
        XCTAssertEqual(remoteItem.data, serverEdit)
        XCTAssertEqual(copies.map(\.data), [macEdit])
    }

    func testSecondEditBeforeTheFetchMakesAnotherCopy() async throws {
        let metadata = addRow(for: remoteItem)
        changeOnServer(remoteItem, to: serverEdit)
        let (firstResult, _) = await edit(metadata)
        let first = try XCTUnwrap(firstResult)

        let secondEdit = Data("edited on the Mac again".utf8)
        try secondEdit.write(to: editedFile)
        let base = String(decoding: first.itemVersion.contentVersion, as: UTF8.self)
        let (second, error) = await edit(first.metadata, base: base, date: editDate.addingTimeInterval(60))

        XCTAssertNil(error)
        XCTAssertEqual(second?.shouldFetchContent, true)
        XCTAssertEqual(remoteItem.data, serverEdit)
        XCTAssertEqual(Set(copies.map(\.data)), [macEdit, secondEdit])
    }

    func testFetchEndsTheConflict() async throws {
        let metadata = addRow(for: remoteItem)
        changeOnServer(remoteItem, to: serverEdit)
        let (result, _) = await edit(metadata)

        let (url, fetched, error) = try await XCTUnwrap(result).fetchContents(dbManager: Self.dbManager)
        defer { url.map { try? FileManager.default.removeItem(at: $0) } }

        XCTAssertNil(error)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(url)), serverEdit)
        let fetchedItem = try XCTUnwrap(fetched)
        XCTAssertEqual(fetchedItem.itemVersion.contentVersion, Data("v2".utf8))

        let (_, editError) = await edit(fetchedItem.metadata, base: "v2")
        XCTAssertNil(editError)
        XCTAssertEqual(remoteItem.data, macEdit)
        XCTAssertEqual(copies.count, 1)
    }

    func testChangedEtagWithSameContentIsNoConflict() async throws {
        let metadata = addRow(for: remoteItem)
        remoteItem.versionIdentifier = "v2"

        let (item, error) = await edit(metadata)

        XCTAssertNil(error)
        XCTAssertEqual(item?.shouldFetchContent, false)
        XCTAssertEqual(remoteItem.data, macEdit)
        XCTAssertTrue(copies.isEmpty)
        XCTAssertEqual(remoteInterface.uploadCalls.map { $0.headers["If-Match"] }, ["\"v1\"", "\"v2\""])
    }

    func testUploadThatAlreadyArrivedIsNoConflict() async throws {
        let metadata = addRow(for: remoteItem)
        changeOnServer(remoteItem, to: macEdit)

        let (item, error) = await edit(metadata)

        XCTAssertNil(error)
        XCTAssertEqual(item?.shouldFetchContent, false)
        XCTAssertEqual(item?.metadata.etag, "v2")
        XCTAssertTrue(copies.isEmpty)
        XCTAssertEqual(remoteInterface.uploadCalls.count, 1)
    }

    func testSameSizeButOtherContentIsAConflict() async throws {
        let metadata = addRow(for: remoteItem)
        let sameSize = Data(repeating: 0x78, count: macEdit.count)
        changeOnServer(remoteItem, to: sameSize)

        _ = await edit(metadata)

        XCTAssertEqual(remoteItem.data, sameSize)
        XCTAssertEqual(copies.map(\.data), [macEdit])
    }

    func testEditOfFileDeletedOnTheServerIsKept() async throws {
        let metadata = addRow(for: remoteItem)
        rootItem.children = []

        let (_, error) = await edit(metadata)

        XCTAssertNil(error)
        XCTAssertEqual(rootItem.children.map(\.name), ["report.txt"])
        XCTAssertEqual(rootItem.children.first?.data, macEdit)
        XCTAssertEqual(remoteInterface.uploadCalls.last?.headers["If-None-Match"], "*")
    }

    func testFailedCopyIsRetriedWithoutLosingAnything() async throws {
        let metadata = addRow(for: remoteItem)
        changeOnServer(remoteItem, to: serverEdit)
        remoteInterface.uploadInterceptor = { path in
            path.contains("conflict from Mac") ? NKError(errorCode: -1009, errorDescription: "Offline") : nil
        }

        let (item, error) = await edit(metadata)

        XCTAssertNil(item)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
        XCTAssertEqual(remoteItem.data, serverEdit)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: metadata.ocId)?.status, Status.uploadError.rawValue)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: metadata.ocId)?.etag, "v1")

        remoteInterface.uploadInterceptor = nil
        let (retried, retryError) = await edit(metadata)
        XCTAssertNil(retryError)
        XCTAssertEqual(retried?.shouldFetchContent, true)
        XCTAssertEqual(copies.map(\.data), [macEdit])
    }

    /// The copy arrived but the extension was stopped before it could store that.
    func testRetryFindsTheCopyItAlreadyMade() async throws {
        let metadata = addRow(for: remoteItem)
        changeOnServer(remoteItem, to: serverEdit)
        _ = await edit(metadata)
        Self.dbManager.addItemMetadata(metadata)

        _ = await edit(metadata)

        XCTAssertEqual(copies.count, 1)
    }

    func testTakenCopyNameIsNotOverwritten() async throws {
        let metadata = addRow(for: remoteItem)
        changeOnServer(remoteItem, to: serverEdit)
        let taken = makeRemoteItem(name: conflictCopyFileName(for: "report.txt", date: editDate, attempt: 1), in: rootItem)

        _ = await edit(metadata)

        XCTAssertEqual(taken.data, original)
        XCTAssertEqual(copies.filter { $0 !== taken }.map(\.data), [macEdit])
    }

    func testConflictThatPersistsFailsTransiently() async throws {
        let metadata = addRow(for: remoteItem)
        remoteInterface.uploadError = NKError(statusCode: 412, fallbackDescription: "Precondition Failed")

        let (item, error) = await edit(metadata)

        XCTAssertNil(item)
        XCTAssertEqual((error as NSError?)?.domain, NSCocoaErrorDomain)
        XCTAssertEqual((error as NSError?)?.code, NSFileWriteUnknownError)
    }

    func testAppThatHandlesConflictsGetsTheError() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("Needs macOS 26")
        }
        let metadata = addRow(for: remoteItem)
        changeOnServer(remoteItem, to: serverEdit)

        let (_, error) = await edit(metadata, options: .failOnConflict)

        XCTAssertEqual((error as? NSFileProviderError)?.code, .localVersionConflictingWithServer)
        XCTAssertEqual(remoteItem.data, serverEdit)
        XCTAssertTrue(copies.isEmpty)
    }

    // MARK: - New files

    private func createFile(named name: String = "report.txt", chunkSize: Int? = nil) async -> (Item?, Error?) {
        var metadata = SendableItemMetadata(ocId: "template", fileName: name, account: Self.account)
        metadata.contentType = "text/plain"
        metadata.date = editDate
        metadata.size = Int64(macEdit.count)
        let template = Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
        return await Item.create(
            basedOn: template, contents: editedFile, account: Self.account, remoteInterface: remoteInterface,
            forcedChunkSize: chunkSize, progress: Progress(), dbManager: Self.dbManager, log: FileProviderLogMock()
        )
    }

    /// Both files exist afterwards, and the created item is the copy.
    private func assertBothKept(_ created: (Item?, Error?), serverData: Data?, line: UInt = #line) throws {
        XCTAssertNil(created.1, line: line)
        let item = try XCTUnwrap(created.0, line: line)
        XCTAssertEqual(remoteItem.data, serverData, line: line)
        XCTAssertEqual(copies.map(\.data), [macEdit], line: line)
        XCTAssertEqual(item.filename, copies.first?.name, line: line)
        XCTAssertEqual(item.itemIdentifier.rawValue, copies.first?.identifier, line: line)
        XCTAssertFalse(item.shouldFetchContent, line: line)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: remoteItem.identifier), "The server's file must still be reported as new", line: line)
    }

    func testNewFileWithAFreeNameIsUploadedOnce() async throws {
        remoteInterface.uploadIdentifierOverride = "01717451ocxsqlzozdwk"
        let (item, error) = await createFile(named: "new.txt")

        XCTAssertNil(error)
        XCTAssertEqual(item?.filename, "new.txt")
        XCTAssertEqual(item?.metadata.fileId, "1717451")
        XCTAssertEqual(remoteInterface.uploadCalls.map { $0.headers["If-None-Match"] }, ["*"])
    }

    func testNewFileDoesNotReplaceAnUnknownServerFile() async throws {
        try await assertBothKept(createFile(), serverData: original)
    }

    func testNewChunkedFileDoesNotReplaceAnUnknownServerFile() async throws {
        try await assertBothKept(createFile(chunkSize: 5), serverData: original)
    }

    func testNewFileOfTheSameSizeIsComparedByContent() async throws {
        remoteItem.data = Data(macEdit.reversed())
        try await assertBothKept(createFile(), serverData: Data(macEdit.reversed()))
    }

    func testNewFileDoesNotFailOnAFolderOfItsName() async throws {
        remoteItem = makeRemoteItem(name: "notes", in: rootItem, directory: true)
        try await assertBothKept(createFile(named: "notes"), serverData: nil)
    }

    func testRetriedCreationFindsItsOwnFile() async throws {
        remoteItem.data = macEdit
        let (item, error) = await createFile()

        XCTAssertNil(error)
        XCTAssertEqual(item?.itemIdentifier.rawValue, remoteItem.identifier)
        XCTAssertEqual(item?.filename, "report.txt")
        XCTAssertEqual(rootItem.children.count, 1)
    }

    func testRetriedCreationFindsItsOwnCopy() async throws {
        let first = await createFile()
        let second = await createFile()

        try assertBothKept(second, serverData: original)
        XCTAssertEqual(first.0?.itemIdentifier, second.0?.itemIdentifier)
    }

    func testFailedCopyOfANewFileIsReported() async throws {
        remoteInterface.uploadInterceptor = { $0.contains("(conflict from Mac ") ? NKError(statusCode: 507, fallbackDescription: "Full") : nil }
        let (item, error) = await createFile()

        XCTAssertNil(item)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .insufficientQuota)
        XCTAssertEqual(remoteItem.data, original)
    }

    func testExecutableChangeKeepsTheFetchRequest() async throws {
        let metadata = addRow(for: remoteItem)
        changeOnServer(remoteItem, to: serverEdit)
        let (result, _) = await edit(metadata)
        let modified = try XCTUnwrap(result)
        var previous = metadata
        previous.isExecutable = true

        let completed = await Item.completeFolderModeChange(previous: previous, modified: modified, itemTarget: modified, changedFields: [], dbManager: Self.dbManager)

        XCTAssertTrue(completed.metadata.isExecutable)
        XCTAssertTrue(completed.shouldFetchContent)
    }

    func testQueriesBeforeTheUploadCarryNoPreconditions() async throws {
        nonisolated(unsafe) var headers: [[String: String]] = []
        remoteInterface.enumerateCallHandler = { _, _, _, _, _, _, options, _ in
            headers.append(options.customHeader ?? [:])
        }

        _ = await edit(addRow(for: remoteItem))

        XCTAssertFalse(headers.isEmpty)
        XCTAssertTrue(headers.allSatisfy { $0["If-Match"] == nil && $0["If-None-Match"] == nil && $0["If"] == nil })
    }

    // MARK: - Files locked by an open Office document

    private let token = "files_lock/test-token"

    /// Create the "~$" file Word puts next to an open document, which locks the document on the server.
    private func openInWord() async {
        remoteInterface.lockUnlockResult = NKLock(
            owner: Self.account.id, ownerEditor: "", ownerType: .token, ownerDisplayName: "",
            time: nil, timeOut: nil, token: token, etag: "etag-after-lock"
        )
        let lockFile = SendableItemMetadata(ocId: "lock-file", fileName: "~$report.docx", account: Self.account)
        _ = await Item.createLockFile(
            basedOn: Item(metadata: lockFile, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager),
            parentItemIdentifier: .rootContainer,
            parentItemRemotePath: Self.account.davFilesUrl,
            progress: Progress(),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
    }

    private func addDocument() -> (MockRemoteItem, SendableItemMetadata) {
        let document = makeRemoteItem(name: "report.docx", in: rootItem)
        return (document, addRow(for: document))
    }

    private func row(_ metadata: SendableItemMetadata) throws -> SendableItemMetadata {
        try XCTUnwrap(Self.dbManager.itemMetadata(ocId: metadata.ocId))
    }

    func testSaveOfLockedDocumentIsUploadedOnce() async throws {
        let (document, metadata) = addDocument()
        await openInWord()
        let locked = try row(metadata)
        XCTAssertEqual(locked.lockToken, token)
        XCTAssertEqual(locked.etag, "etag-after-lock")

        let (item, error) = await edit(locked)

        XCTAssertNil(error)
        XCTAssertNotNil(item)
        XCTAssertEqual(document.data, macEdit)
        XCTAssertEqual(remoteInterface.uploadCalls.count, 1)
        XCTAssertTrue(copies.isEmpty)
    }

    func testServerEditFromBeforeTheLockIsNotOverwritten() async throws {
        let (document, metadata) = addDocument()
        changeOnServer(document, to: serverEdit)
        await openInWord()
        let locked = try row(metadata)
        XCTAssertEqual(locked.lockToken, token)
        XCTAssertEqual(locked.etag, "v1", "The new etag would hide the server's edit.")

        let (item, error) = await edit(locked)

        XCTAssertNil(error)
        XCTAssertEqual(item?.shouldFetchContent, true)
        XCTAssertEqual(document.data, serverEdit)
        XCTAssertEqual(copies.map(\.data), [macEdit])
        XCTAssertEqual(try row(metadata).lockToken, token, "The document is still open and locked.")
    }

    func testServerEditFromBeforeTheLockIsStillFetched() async throws {
        let (document, metadata) = addDocument()
        changeOnServer(document, to: serverEdit)
        await openInWord()
        XCTAssertEqual(try row(metadata).lockToken, token)

        _ = await Enumerator.readServerUrl(
            Self.account.davFilesUrl, account: Self.account, remoteInterface: remoteInterface,
            dbManager: Self.dbManager, depth: .targetAndDirectChildren, log: FileProviderLogMock()
        )

        let updated = try row(metadata)
        XCTAssertNotEqual(updated.fileProviderContentVersion ?? updated.etag, "v1")
        XCTAssertEqual(updated.lockToken, token)
    }

    func testChangedEtagOfLockedDocumentIsNoConflict() async throws {
        let (document, metadata) = addDocument()
        await openInWord()
        document.versionIdentifier = "etag-after-tag"

        let (_, error) = try await edit(row(metadata))

        XCTAssertNil(error)
        XCTAssertEqual(document.data, macEdit)
        XCTAssertTrue(copies.isEmpty)
        XCTAssertNotNil(remoteInterface.lastUploadIfHeader, "The repeated upload needs the token too.")
    }

    func testSaveAfterTheLockEndedOnTheServer() async throws {
        let (document, metadata) = addDocument()
        await openInWord()
        document.locked = false

        let (_, error) = try await edit(row(metadata))

        XCTAssertNil(error)
        XCTAssertEqual(document.data, macEdit)
        XCTAssertTrue(copies.isEmpty)
    }

    func testAppThatHandlesConflictsGetsTheErrorForLockedDocument() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("Requires macOS 26")
        }
        let (document, metadata) = addDocument()
        changeOnServer(document, to: serverEdit)
        await openInWord()

        let (_, error) = try await edit(row(metadata), options: .failOnConflict)

        XCTAssertEqual((error as? NSFileProviderError)?.code, .localVersionConflictingWithServer)
        XCTAssertEqual(document.data, serverEdit)
        XCTAssertTrue(copies.isEmpty)
    }

    func testCopyNames() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        func copyName(_ name: String, attempt: Int = 1) -> String {
            conflictCopyFileName(for: name, date: Date(timeIntervalSince1970: 0), attempt: attempt, timeZone: utc)
        }

        XCTAssertEqual(copyName("a.b.txt"), "a.b (conflict from Mac 1970-01-01 000000).txt")
        XCTAssertEqual(copyName("a.txt", attempt: 2), "a (conflict from Mac 1970-01-01 000000) 2.txt")
        XCTAssertEqual(copyName(".zshrc"), ".zshrc (conflict from Mac 1970-01-01 000000)")
        XCTAssertEqual(copyName("Makefile"), "Makefile (conflict from Mac 1970-01-01 000000)")
        let long = copyName(String(repeating: "ż", count: 120) + ".txt")
        XCTAssertLessThanOrEqual(long.utf8.count, 240)
        XCTAssertTrue(long.hasSuffix(").txt"))
    }
}
