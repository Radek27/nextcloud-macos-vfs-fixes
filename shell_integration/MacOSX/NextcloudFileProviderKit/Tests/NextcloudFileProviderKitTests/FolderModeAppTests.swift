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
/// Apps the system hands over as plain folders, synced file by file with links and executable bits in the manifest.
///
final class FolderModeAppTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    static let dbManager = FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    private final class Template: NSObject, NSFileProviderItem {
        let itemIdentifier: NSFileProviderItemIdentifier
        let parentItemIdentifier: NSFileProviderItemIdentifier
        let filename: String
        let contentType: UTType
        let fileSystemFlags: NSFileProviderFileSystemFlags
        let symlinkTargetPath: String?

        init(_ filename: String, parent: NSFileProviderItemIdentifier, type: UTType, flags: NSFileProviderFileSystemFlags? = nil, target: String? = nil) {
            itemIdentifier = NSFileProviderItemIdentifier(UUID().uuidString)
            parentItemIdentifier = parent
            self.filename = filename
            contentType = type
            fileSystemFlags = flags ?? [.userReadable, .userWritable]
            symlinkTargetPath = target
        }

        var capabilities: NSFileProviderItemCapabilities {
            []
        }
    }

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
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("FolderModeAppTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        UserDefaults.standard.set(true, forKey: BundleSync.enabledDefaultsKey)
        // Written only when a test flushes.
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

    private var appRoot: String { Self.account.davFilesUrl + "/Test.app" }

    private func child(_ path: String) -> MockRemoteItem? {
        var item: MockRemoteItem? = rootItem
        for component in path.split(separator: "/") {
            item = item?.children.first { $0.name == component }
        }
        return item
    }

    private func create(_ template: Template, contents: URL? = nil) async -> (Item?, Error?) {
        await Item.create(basedOn: template, contents: contents, account: Self.account, remoteInterface: remoteInterface, progress: Progress(), dbManager: Self.dbManager, log: FileProviderLogMock())
    }

    private func serverManifest() throws -> BundleManifest {
        try BundleManifest.decode(XCTUnwrap(child("Test.app/\(BundleManifest.fileName)")?.data))
    }

    ///
    /// Test.app/Contents with the executable `run`, the plain `Info.plist` and the link `Current -> run`.
    ///
    private func createApp() async throws -> (app: Item, contents: Item, run: Item, link: Item) {
        let (app, appError) = await create(Template("Test.app", parent: .rootContainer, type: .folder))
        XCTAssertNil(appError)
        let appItem = try XCTUnwrap(app)
        let (contents, contentsError) = await create(Template("Contents", parent: appItem.itemIdentifier, type: .folder))
        XCTAssertNil(contentsError)
        let contentsItem = try XCTUnwrap(contents)

        let runURL = directory.appendingPathComponent("run")
        try Data("#!/bin/sh\n".utf8).write(to: runURL)
        let (run, runError) = await create(Template("run", parent: contentsItem.itemIdentifier, type: .unixExecutable, flags: [.userReadable, .userWritable, .userExecutable]), contents: runURL)
        XCTAssertNil(runError)

        let plistURL = directory.appendingPathComponent("Info.plist")
        try Data("<plist/>".utf8).write(to: plistURL)
        let (_, plistError) = await create(Template("Info.plist", parent: contentsItem.itemIdentifier, type: .propertyList, flags: [.userReadable, .userWritable]), contents: plistURL)
        XCTAssertNil(plistError)

        let (link, linkError) = await create(Template("Current", parent: contentsItem.itemIdentifier, type: .symbolicLink, target: "run"))
        XCTAssertNil(linkError)
        return try (appItem, contentsItem, XCTUnwrap(run), XCTUnwrap(link))
    }

    // MARK: - Paths

    func testAppRootIsTheOutermostApp() {
        let files = Self.account.davFilesUrl
        XCTAssertEqual(BundleSync.folderModeAppRoot(of: files + "/A/Test.app/Contents/Helpers/Inner.app/x", account: Self.account, dbManager: Self.dbManager), files + "/A/Test.app")
        XCTAssertEqual(BundleSync.folderModeAppRoot(of: files + "/A/Test.app", account: Self.account, dbManager: Self.dbManager), files + "/A/Test.app")
        XCTAssertNil(BundleSync.folderModeAppRoot(of: files + "/A/Note.rtfd/TXT.rtf", account: Self.account, dbManager: Self.dbManager))
        XCTAssertNil(BundleSync.folderModeAppRoot(of: files + "/A/notes.app.txt", account: Self.account, dbManager: Self.dbManager))
        XCTAssertEqual(BundleSync.manifestPath(of: files + "/Test.app/Contents/run", inAppRoot: files + "/Test.app"), "Contents/run")
        XCTAssertEqual(BundleSync.manifestPath(of: files + "/Test.app", inAppRoot: files + "/Test.app"), ".")
        XCTAssertNil(BundleSync.manifestPath(of: files + "/Test.apple/x", inAppRoot: files + "/Test.app"))
    }

    // MARK: - Manifest from the database

    func testManifestKeepsEntriesOfFoldersTheDatabaseHasNotListed() {
        var contents = SendableItemMetadata(ocId: "contents", fileName: "Contents", account: Self.account)
        contents.serverUrl = appRoot
        contents.directory = true
        contents.uploaded = true
        contents.visitedDirectory = false
        let server = BundleManifest(entries: [
            ".": .init(type: .dir, mode: 0o755),
            "Contents/run": .init(type: .file, mode: 0o755),
            "Gone/Current": .init(type: .link, mode: 0o755, target: "x"),
            "Top": .init(type: .link, mode: 0o755, target: "Contents")
        ])

        let manifest = BundleSync.folderModeManifest(appRoot: appRoot, rows: [contents], rootRow: nil, serverManifest: server)

        XCTAssertEqual(manifest.entries["Contents/run"]?.mode, 0o755, "Contents was never listed: the server knows better")
        XCTAssertNil(manifest.entries["Gone/Current"], "Gone is not in the listed app folder any more")
        XCTAssertNil(manifest.entries["Top"], "A link the listed app folder no longer has is gone")
        XCTAssertEqual(manifest.layout, BundleSync.folderLayout)
    }

    // MARK: - Creating an app

    func testAppIsCreatedAsFolderWithLinksAndExecutableBitInManifest() async throws {
        let (app, _, run, link) = try await createApp()

        XCTAssertEqual(child("Test.app")?.directory, true, "The app is a server folder, not excluded")
        XCTAssertEqual(app.contentType, .folder)
        XCTAssertNotNil(child("Test.app/Contents/run"))
        XCTAssertNil(child("Test.app/Contents/Current"), "Links are not uploaded")
        XCTAssertTrue(run.fileSystemFlags.contains(.userExecutable))
        XCTAssertEqual(link.contentType, .symbolicLink)
        XCTAssertEqual(link.symlinkTargetPath, "run")
        XCTAssertTrue(link.isDownloaded)
        XCTAssertFalse(link.isUploaded, "Not in the manifest yet")
        XCTAssertNil(child("Test.app/\(BundleManifest.fileName)"), "Written a while after the last change")

        await FolderModeManifestWriter.shared.flush()

        let manifest = try serverManifest()
        XCTAssertEqual(manifest.layout, BundleSync.folderLayout)
        XCTAssertEqual(manifest.entries["Contents/Current"], .init(type: .link, mode: 0o755, target: "run"))
        XCTAssertEqual(manifest.entries["Contents/run"], .init(type: .file, mode: 0o755))
        XCTAssertNil(manifest.entries["Contents/Info.plist"], "Plain files need no entry")
        XCTAssertEqual(Self.dbManager.itemMetadata(link.itemIdentifier)?.uploaded, true)
    }

    func testPackageCopyOfAppSyncedAsFolderIsReportedAsCollision() async throws {
        let (app, _, _, _) = try await createApp()
        await FolderModeManifestWriter.shared.flush()
        let manifestBefore = child("Test.app/\(BundleManifest.fileName)")?.data

        // A local copy of the app that the system still holds as a package, from before apps synced as folders.
        let copy = directory.appendingPathComponent("Copy.app")
        try FileManager.default.createDirectory(at: copy.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: copy.appendingPathComponent("Contents/Extra"))

        let (item, error) = await create(Template("Test.app", parent: .rootContainer, type: .applicationBundle), contents: copy)

        XCTAssertNil(item)
        XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.filenameCollision.rawValue)
        XCTAssertNil(child("Test.app/Contents/Extra"), "The copy is not merged into the app")
        XCTAssertEqual(child("Test.app/\(BundleManifest.fileName)")?.data, manifestBefore)
        XCTAssertFalse(Self.dbManager.isAppHeldAsPackage(ocId: app.itemIdentifier.rawValue))
    }

    func testAppTheSystemAsksTheContentsOfIsHandedBackAsPackage() async throws {
        let (app, _, _, _) = try await createApp()
        await FolderModeManifestWriter.shared.flush()
        XCTAssertEqual(app.contentType, .folder)

        // Only packages are fetched as a whole, so the system holds this app as one, from an older build.
        let (url, fetched, error) = await app.fetchContents(dbManager: Self.dbManager)

        XCTAssertNil(error)
        let item = try XCTUnwrap(fetched)
        XCTAssertTrue(item.contentType.conforms(to: .applicationBundle), "As a folder the system refuses it, with everything it saves at the same time")
        XCTAssertNotEqual(item.itemVersion.contentVersion, Data(Item.plainFolderContentVersion.utf8))
        let contents = try XCTUnwrap(url)
        defer { try? FileManager.default.removeItem(at: contents) }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: contents.appendingPathComponent("Contents/Current").path), "run")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: contents.appendingPathComponent("Contents/run").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: contents.appendingPathComponent(BundleManifest.fileName).path))

        // Later replies about it, such as a listing, must agree.
        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(app.itemIdentifier))
        let relisted = Item(metadata: stored, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, displayFileActions: false, remoteSupportsTrash: true, log: FileProviderLogMock())
        XCTAssertTrue(relisted.contentType.conforms(to: .applicationBundle))
    }

    private func makeNote(_ name: String, extra: Bool = false) throws -> URL {
        let note = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: note, withIntermediateDirectories: true)
        try Data("{\\rtf1}".utf8).write(to: note.appendingPathComponent("TXT.rtf"))
        if extra {
            try Data("copy".utf8).write(to: note.appendingPathComponent("Extra"))
        }
        return note
    }

    func testCopyOfAKnownPackageIsReportedAsCollision() async throws {
        let (note, noteError) = try await create(Template("Note.rtfd", parent: .rootContainer, type: .rtfd), contents: makeNote("Note.rtfd"))
        XCTAssertNil(noteError)
        XCTAssertNotNil(note)
        let manifestBefore = child("Note.rtfd/\(BundleManifest.fileName)")?.data

        // The system's copy "Note 2.rtfd" arrives still named after the original.
        let (item, error) = try await create(Template("Note.rtfd", parent: .rootContainer, type: .rtfd), contents: makeNote("Note 2.rtfd", extra: true))

        XCTAssertNil(item)
        XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.filenameCollision.rawValue)
        XCTAssertNil(child("Note.rtfd/Extra"), "The copy is not merged into the original")
        XCTAssertEqual(child("Note.rtfd/\(BundleManifest.fileName)")?.data, manifestBefore)
    }

    func testRetryOfABundleCreationAdoptsTheFolderItMade() async throws {
        let (note, noteError) = try await create(Template("Note.rtfd", parent: .rootContainer, type: .rtfd), contents: makeNote("Note.rtfd"))
        XCTAssertNil(noteError)
        XCTAssertNotNil(note)

        // An earlier attempt of this creation made the server folder, which a listing then stored, and failed after.
        let retry = Template("Note.rtfd", parent: .rootContainer, type: .rtfd)
        Self.dbManager.recordBundleCreate(itemIdentifier: retry.itemIdentifier.rawValue, remotePath: Self.account.davFilesUrl + "/Note.rtfd")

        let (item, error) = try await create(retry, contents: makeNote("Retry.rtfd", extra: true))

        XCTAssertNil(error)
        XCTAssertNotNil(item)
        XCTAssertNotNil(child("Note.rtfd/Extra"))
    }

    func testRepeatOfACompletedBundleCreationUpdatesTheSameItem() async throws {
        // The system may ask again to create a bundle whose creation already completed, with the same identifier.
        let template = Template("Sparkle.framework", parent: .rootContainer, type: .package)
        let (first, firstError) = try await create(template, contents: makeNote("Sparkle.framework"))
        XCTAssertNil(firstError)
        let firstItem = try XCTUnwrap(first)

        let (again, error) = try await create(template, contents: makeNote("Sparkle again.framework", extra: true))

        XCTAssertNil(error, "A repeat of a completed creation is not a copy")
        XCTAssertEqual(again?.itemIdentifier, firstItem.itemIdentifier)
        XCTAssertNotNil(child("Sparkle.framework/Extra"))
    }

    func testFrameworkIsPresentedAsPackage() async throws {
        // The system holds a framework as a package, although its type is only a bundle. Presented as anything else,
        // every reply about it is refused ("itemKindMismatch") and it is listed file by file, without its links.
        let (created, error) = try await create(Template("Sparkle.framework", parent: .rootContainer, type: .package), contents: makeNote("Sparkle.framework"))
        XCTAssertNil(error)
        let item = try XCTUnwrap(created)
        XCTAssertTrue(item.contentType.conforms(to: .package), "Got \(item.contentType)")

        let listed = try XCTUnwrap(child("Sparkle.framework")).toItemMetadata(account: Self.account)
        let relisted = Item(metadata: listed, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, displayFileActions: false, remoteSupportsTrash: true, log: FileProviderLogMock())
        XCTAssertTrue(relisted.contentType.conforms(to: .package), "Got \(relisted.contentType)")
        XCTAssertTrue(BundleSync.isPresentedAsPackage(folderNamed: "Sparkle.framework", isAppHeldAsPackage: { false }, isServerBundle: { false }, isHeldAsPlainFolder: { false }))
    }

    // MARK: - Packages sent as plain folders

    func testPackageSentAsFolderIsSyncedLikeAnApp() async throws {
        let (created, error) = await create(Template("Show.rtfd", parent: .rootContainer, type: .folder))
        XCTAssertNil(error)
        let package = try XCTUnwrap(created)
        XCTAssertEqual(package.contentType, .folder, "The system refuses any other type")

        let runURL = directory.appendingPathComponent("run")
        try Data("#!/bin/sh\n".utf8).write(to: runURL)
        let (_, runError) = await create(Template("run", parent: package.itemIdentifier, type: .unixExecutable, flags: [.userReadable, .userWritable, .userExecutable]), contents: runURL)
        XCTAssertNil(runError)
        let (link, linkError) = await create(Template("Current", parent: package.itemIdentifier, type: .symbolicLink, target: "run"))
        XCTAssertNil(linkError)
        XCTAssertEqual(link?.symlinkTargetPath, "run")
        await FolderModeManifestWriter.shared.flush()

        let manifest = try BundleManifest.decode(XCTUnwrap(child("Show.rtfd/\(BundleManifest.fileName)")?.data))
        XCTAssertEqual(manifest.entries["Current"], .init(type: .link, mode: 0o755, target: "run"))
        XCTAssertEqual(manifest.entries["run"], .init(type: .file, mode: 0o755))

        // A listing keeps the link, hides the manifest and does not turn the folder into a package.
        let url = Self.account.davFilesUrl + "/Show.rtfd"
        let read = await Enumerator.readServerUrl(url, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertNil(read.error)
        XCTAssertEqual(Set(read.metadatas?.map(\.fileName) ?? []), ["Show.rtfd", "run", "Current"])
        let stored = try XCTUnwrap(Self.dbManager.itemMetadata(package.itemIdentifier))
        let relisted = Item(metadata: stored, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, displayFileActions: false, remoteSupportsTrash: true, log: FileProviderLogMock())
        XCTAssertEqual(relisted.contentType, .folder)
        XCTAssertFalse(Self.dbManager.isPresentedPackageOrInsideOne(folderUrl: url, homeUrl: Self.account.davFilesUrl), "Changes inside it are scanned")
    }

    func testCopyOfAKnownPackageSentAsFolderIsReportedAsCollision() async throws {
        let (note, noteError) = try await create(Template("Note.rtfd", parent: .rootContainer, type: .rtfd), contents: makeNote("Note.rtfd"))
        XCTAssertNil(noteError)

        // The system's copy "Note 2.rtfd" arrives as a plain folder, still named after the original.
        let (item, error) = await create(Template("Note.rtfd", parent: .rootContainer, type: .folder))

        XCTAssertNil(item, "The copy must not become the original")
        XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.filenameCollision.rawValue)
        XCTAssertEqual(try XCTUnwrap(note).contentType, .rtfd, "The original stays a package")

        let (renamed, renamedError) = await create(Template("Note 2.rtfd", parent: .rootContainer, type: .folder))
        XCTAssertNil(renamedError)
        XCTAssertEqual(renamed?.contentType, .folder)
    }

    func testRepeatOfAPackageSentAsFolderFindsItsOwnFolder() async throws {
        let template = Template("Show.rtfd", parent: .rootContainer, type: .folder)
        let (first, firstError) = await create(template)
        XCTAssertNil(firstError)
        let (again, error) = await create(template)
        XCTAssertNil(error)
        XCTAssertEqual(again?.itemIdentifier, try XCTUnwrap(first).itemIdentifier)
    }

    func testServerAppIsPresentedAsFolderOnlyWhileAppsSync() {
        var metadata = SendableItemMetadata(ocId: "app", fileName: "Server.app", account: Self.account)
        metadata.directory = true
        metadata.contentType = "httpd/unix-directory"
        let item = Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager)
        XCTAssertEqual(item.contentType, .folder)

        UserDefaults.standard.set(false, forKey: BundleSync.enabledDefaultsKey)
        XCTAssertTrue(item.contentType.conforms(to: .bundle))
    }

    func testLinkOutsideAppIsExcludedFromSync() async {
        // Excluded, the link stays on this Mac and the system stops asking to create it.
        let (_, error) = await create(Template("Loose", parent: .rootContainer, type: .symbolicLink, target: "x"))
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertNil(child("Loose"))
    }

    func testAppIsRefusedWhenBundleSyncIsOff() async {
        UserDefaults.standard.set(false, forKey: BundleSync.enabledDefaultsKey)
        let (_, error) = await create(Template("Test.app", parent: .rootContainer, type: .folder))
        XCTAssertEqual((error as? NSFileProviderError)?.code, .excludedFromSync)
        XCTAssertNil(child("Test.app"))
    }

    // MARK: - Listing an app

    func testListingInsideAppHidesManifestAndPresentsLinksAndExecutables() async throws {
        let (app, contents, run, link) = try await createApp()
        await FolderModeManifestWriter.shared.flush()
        await FolderModeManifestCache.shared.forgetAll()
        // As on another Mac: nothing known about what is inside the app.
        Self.dbManager.removeItemMetadata(ocId: link.itemIdentifier.rawValue)
        var stored = try XCTUnwrap(Self.dbManager.itemMetadata(run.itemIdentifier))
        stored.isExecutable = false
        Self.dbManager.addItemMetadata(stored)

        let rootRead = await Enumerator.readServerUrl(appRoot, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertNil(rootRead.error)
        XCTAssertEqual(rootRead.metadatas?.map(\.fileName).filter { $0 != app.filename }, ["Contents"], "The manifest is never listed")

        let read = await Enumerator.readServerUrl(appRoot + "/Contents", account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertNil(read.error)
        let listed = try XCTUnwrap(read.metadatas)
        XCTAssertEqual(Set(listed.map(\.fileName)), ["Contents", "run", "Info.plist", "Current"])
        XCTAssertEqual(listed.first { $0.fileName == "Current" }?.symlinkTarget, "run")
        XCTAssertEqual(listed.first { $0.fileName == "run" }?.isExecutable, true)
        XCTAssertEqual(listed.first { $0.fileName == "Info.plist" }?.isExecutable, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(account: Self.account.ncKitAccount, locatedAtRemoteUrl: appRoot + "/Contents/Current")?.symlinkTarget, "run")

        // Listed again: the same link, not a new one.
        let firstId = try XCTUnwrap(listed.first { $0.fileName == "Current" }?.ocId)
        await FolderModeManifestCache.shared.forgetAll()
        let again = await Enumerator.readServerUrl(appRoot + "/Contents", account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertEqual(again.metadatas?.first { $0.fileName == "Current" }?.ocId, firstId)
        XCTAssertTrue(again.changes?.deleted.isEmpty ?? true)
        _ = contents
    }

    private func scanWorkingSet() async throws -> (updated: [SendableItemMetadata], deleted: [SendableItemMetadata], hadFailure: Bool) {
        let enumerator = try Enumerator(enumeratedItemIdentifier: .workingSet, account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        return await enumerator.scanMaterialisedItemsForRemoteChanges()
    }

    /// The server has no links, so a scan asking for them took them for deleted. It did when it had no reason to list
    /// their folder first.
    func testScanKeepsLinks() async throws {
        let (_, contents, _, link) = try await createApp()
        await FolderModeManifestWriter.shared.flush()
        Self.dbManager.workingSetScanMemory.reset()
        var folder = try XCTUnwrap(Self.dbManager.itemMetadata(contents.itemIdentifier))
        folder.visitedDirectory = false
        Self.dbManager.addItemMetadata(folder)
        XCTAssertTrue(Self.dbManager.materialisedItemMetadatas(account: Self.account.ncKitAccount).contains { $0.ocId == link.itemIdentifier.rawValue })

        let (_, deleted, hadFailure) = try await scanWorkingSet()

        XCTAssertFalse(hadFailure)
        XCTAssertEqual(deleted.map(\.fileName), [])
        XCTAssertEqual(Self.dbManager.itemMetadata(link.itemIdentifier)?.deleted, false)
    }

    func testScanBringsBackLinksWronglyMarkedDeleted() async throws {
        let (_, _, _, link) = try await createApp()
        await FolderModeManifestWriter.shared.flush()
        Self.dbManager.workingSetScanMemory.reset()
        _ = try await scanWorkingSet()
        Self.dbManager.deleteItemMetadata(ocId: link.itemIdentifier.rawValue)

        let (updated, deleted, _) = try await scanWorkingSet()

        XCTAssertEqual(updated.filter { $0.symlinkTarget != nil }.map(\.fileName), ["Current"])
        XCTAssertFalse(deleted.contains { $0.ocId == updated.first { $0.symlinkTarget != nil }?.ocId })
        XCTAssertEqual(Self.dbManager.itemMetadata(account: Self.account.ncKitAccount, locatedAtRemoteUrl: appRoot + "/Contents/Current")?.deleted, false)
    }

    func testListingDoesNotBringBackALinkJustDeleted() async throws {
        let (_, _, _, link) = try await createApp()
        await FolderModeManifestWriter.shared.flush()
        let deleteError = await link.delete(dbManager: Self.dbManager)
        XCTAssertNil(deleteError)

        for isWritten in [false, true] {
            if isWritten {
                await FolderModeManifestWriter.shared.flush()
            }
            let read = await Enumerator.readServerUrl(appRoot + "/Contents", account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
            XCTAssertNil(read.error)
            XCTAssertEqual(read.metadatas?.filter { $0.symlinkTarget != nil }.map(\.fileName), [])
        }
    }

    // MARK: - Changing an app

    func testDeletingAndRenamingLinksUpdatesManifest() async throws {
        let (_, contents, _, link) = try await createApp()
        let (second, _) = await create(Template("Second", parent: contents.itemIdentifier, type: .symbolicLink, target: "Info.plist"))
        await FolderModeManifestWriter.shared.flush()
        XCTAssertNotNil(try serverManifest().entries["Contents/Second"])

        let renamed = await link.modify(itemTarget: Template("Latest", parent: contents.itemIdentifier, type: .symbolicLink, target: "run"), changedFields: [.filename], contents: nil, dbManager: Self.dbManager)
        XCTAssertNil(renamed.1)
        XCTAssertEqual(renamed.0?.filename, "Latest")
        XCTAssertEqual(renamed.0?.itemIdentifier, link.itemIdentifier)

        // Listed before the manifest is written: the renamed link does not come back under its old name.
        let pending = await Enumerator.readServerUrl(appRoot + "/Contents", account: Self.account, remoteInterface: remoteInterface, dbManager: Self.dbManager, log: FileProviderLogMock())
        XCTAssertEqual(Set(pending.metadatas?.filter { $0.symlinkTarget != nil }.map(\.fileName) ?? []), ["Latest", "Second"])

        let deleteError = await try XCTUnwrap(second).delete(dbManager: Self.dbManager)
        XCTAssertNil(deleteError)
        await FolderModeManifestWriter.shared.flush()

        let manifest = try serverManifest()
        XCTAssertNil(manifest.entries["Contents/Current"])
        XCTAssertNil(manifest.entries["Contents/Second"])
        XCTAssertEqual(manifest.entries["Contents/Latest"]?.target, "run")
    }

    func testLinkCannotLeaveItsApp() async throws {
        let (_, _, _, link) = try await createApp()
        let (_, error) = await link.modify(itemTarget: Template("Current", parent: .rootContainer, type: .symbolicLink, target: "run"), changedFields: [.parentItemIdentifier], contents: nil, dbManager: Self.dbManager)
        XCTAssertEqual((error as NSError?)?.code, NSFeatureUnsupportedError)
    }

    func testChmodRecordsExecutableBit() async throws {
        let (_, contents, run, _) = try await createApp()
        await FolderModeManifestWriter.shared.flush()
        let previous = try XCTUnwrap(Self.dbManager.itemMetadata(run.itemIdentifier))

        let target = Template("run", parent: contents.itemIdentifier, type: .unixExecutable, flags: [.userReadable, .userWritable])
        let changed = await Item.completeFolderModeChange(previous: previous, modified: run, itemTarget: target, changedFields: [.fileSystemFlags], dbManager: Self.dbManager)
        XCTAssertFalse(changed.fileSystemFlags.contains(.userExecutable))
        await FolderModeManifestWriter.shared.flush()
        XCTAssertNil(try serverManifest().entries["Contents/run"])
    }

    func testNewContentsKeepTheExecutableBit() async throws {
        let (_, contents, run, _) = try await createApp()
        await FolderModeManifestWriter.shared.flush()
        let previous = try XCTUnwrap(Self.dbManager.itemMetadata(run.itemIdentifier))
        XCTAssertTrue(previous.isExecutable)

        let target = Template("run", parent: contents.itemIdentifier, type: .unixExecutable, flags: [.userReadable, .userWritable])
        let changed = await Item.completeFolderModeChange(previous: previous, modified: run, itemTarget: target, changedFields: [.contents, .contentModificationDate], dbManager: Self.dbManager)
        XCTAssertTrue(changed.fileSystemFlags.contains(.userExecutable))
        await FolderModeManifestWriter.shared.flush()
        XCTAssertNotNil(try serverManifest().entries["Contents/run"])
    }
}
