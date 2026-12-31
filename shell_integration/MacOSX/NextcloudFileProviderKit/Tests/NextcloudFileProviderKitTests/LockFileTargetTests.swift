//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import RealmSwift
import TestInterface
import XCTest

/// Which document a lock file next to it stands for.
final class LockFileTargetTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    static let dbManager = FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    /// An in-memory database is emptied as soon as no instance of it is open.
    private var keepAliveRealm: Realm?

    override func setUp() {
        super.setUp()
        Realm.Configuration.defaultConfiguration.inMemoryIdentifier = name
        keepAliveRealm = Self.dbManager.ncDatabase()
    }

    override func tearDown() {
        keepAliveRealm = nil
        super.tearDown()
    }

    private func add(_ names: String..., in folder: String = "", directory: Bool = false, deleted: Bool = false) {
        for name in names {
            var metadata = SendableItemMetadata(ocId: folder + "/" + name, fileName: name, account: Self.account)
            metadata.serverUrl += folder
            metadata.directory = directory
            metadata.deleted = deleted
            Self.dbManager.addItemMetadata(metadata)
        }
    }

    private func target(of lockFile: String) -> String? {
        lockFileTargetName(forLockFileName: lockFile, parentServerUrl: Self.account.davFilesUrl, dbManager: Self.dbManager)
    }

    func testOtherFolderIsIgnored() {
        add("Report.docx", "Document.docx", "a.odt", in: "/other")
        XCTAssertNil(target(of: "~$Report.docx"))
        XCTAssertNil(target(of: "~$cument.docx"))
        XCTAssertNil(target(of: ".~lock.a.odt#"))
    }

    func testLibreOfficeNeedsTheExactName() {
        add("Pozvanka.odt")
        XCTAssertNil(target(of: ".~lock.a.odt#"))
        XCTAssertNil(target(of: ".~lock.zvanka.odt#"))
        add("a.odt")
        XCTAssertEqual(target(of: ".~lock.a.odt#"), "a.odt")
    }

    func testWordShortensNamesOfSevenOrMoreCharacters() {
        add("Report.docx", "Reports.docx", "Document.docx")
        XCTAssertEqual(target(of: "~$Report.docx"), "Report.docx")
        XCTAssertEqual(target(of: "~$eports.docx"), "Reports.docx")
        XCTAssertEqual(target(of: "~$cument.docx"), "Document.docx")
        XCTAssertNil(target(of: "~$port.docx"), "Word does not shorten a name of six characters.")
        XCTAssertNil(target(of: "~$ment.docx"), "Word leaves out two characters at most.")
    }

    func testExactNameIsPreferredOverShortenedOne() {
        add("My Budget.xlsx", "Budget.xlsx", "ABBudget.xlsx")
        XCTAssertEqual(target(of: "~$Budget.xlsx"), "Budget.xlsx")
    }

    func testNoDocumentIsChosenIfSeveralFit() {
        add("Document.docx", "Monument.docx", "Argument.docx", "Xycument.docx")
        XCTAssertNil(target(of: "~$cument.docx"))
        XCTAssertEqual(target(of: "~$nument.docx"), "Monument.docx")
    }

    func testFoldersDeletedFilesAndLockFilesAreIgnored() {
        add("Document.docx", directory: true)
        add("Xycument.docx", deleted: true)
        add("~$cument.docx")
        XCTAssertNil(target(of: "~$cument.docx"))
    }

    func testAccentsMayBeEncodedDifferently() {
        let composed = "P\u{159}\u{ed}loha.docx"
        let decomposed = "Pr\u{30c}i\u{301}loha.docx"
        add(composed)
        XCTAssertEqual(target(of: ".~lock.\(decomposed)#"), composed)
        XCTAssertEqual(target(of: "~$i\u{301}loha.docx"), nil, "Seven characters: only the first is left out.")
        XCTAssertEqual(target(of: "~$r\u{30c}i\u{301}loha.docx"), composed)
    }

    func testSandboxSuffixIsIgnored() {
        add("Report.docx", "~$Report.docx")
        XCTAssertEqual(target(of: "~$Report.docx.sb-d215eb53-IBAwfU"), "Report.docx")
    }

    /// Another document that fits the lock file must not keep the first one locked.
    func testClosingUnlocksTheDocumentLockedOnOpening() async throws {
        let rootItem = MockRemoteItem.rootItem(account: Self.account)
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.lockUnlockResult = NKLock(
            owner: Self.account.id, ownerEditor: "", ownerType: .token, ownerDisplayName: "",
            time: nil, timeOut: nil, token: "files_lock/test-token", etag: nil
        )
        func addDocument(_ name: String) -> MockRemoteItem {
            let document = MockRemoteItem(
                identifier: name, name: name, remotePath: rootItem.remotePath + "/" + name, data: Data("text".utf8),
                account: Self.account.ncKitAccount, username: Self.account.username, userId: Self.account.id, serverUrl: Self.account.serverUrl
            )
            document.parent = rootItem
            rootItem.children.append(document)
            Self.dbManager.addItemMetadata(document.toItemMetadata(account: Self.account))
            return document
        }
        let opened = addDocument("Document.docx")

        let template = Item(
            metadata: SendableItemMetadata(ocId: "lock-file", fileName: "~$cument.docx", account: Self.account),
            parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager
        )
        let (created, error) = await Item.createLockFile(
            basedOn: template,
            parentItemIdentifier: .rootContainer,
            parentItemRemotePath: Self.account.davFilesUrl,
            progress: Progress(),
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(error)
        XCTAssertTrue(opened.locked)

        let other = addDocument("Xycument.docx")
        other.locked = true
        // As after a restart of the extension: the lock file comes from the database.
        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: XCTUnwrap(created).itemIdentifier.rawValue))
        let lockFile = Item(
            metadata: stored, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager
        )
        let deletionError = await lockFile.delete(dbManager: Self.dbManager)

        XCTAssertNil(deletionError)
        XCTAssertFalse(opened.locked)
        XCTAssertTrue(other.locked)
    }
}
