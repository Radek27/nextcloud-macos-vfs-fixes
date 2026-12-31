//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import RealmSwift
import TestInterface
import XCTest

final class PresentedPackagesTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    static let dbManager = FilesDatabaseManager(account: account, databaseDirectory: makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())

    private var keepAliveRealm: Realm?
    private var files: String { Self.account.davFilesUrl }

    override func setUp() {
        super.setUp()
        _ = Self.dbManager
        Realm.Configuration.defaultConfiguration.inMemoryIdentifier = name
        keepAliveRealm = Self.dbManager.ncDatabase()
        UserDefaults.standard.set(true, forKey: BundleSync.enabledDefaultsKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: BundleSync.enabledDefaultsKey)
        keepAliveRealm = nil
        super.tearDown()
    }

    private func addFolder(_ name: String) {
        var metadata = SendableItemMetadata(ocId: "id-" + name, fileName: name, account: Self.account)
        metadata.directory = true
        Self.dbManager.addItemMetadata(metadata)
    }

    private func mark(_ mark: Object) throws {
        let database = Self.dbManager.ncDatabase()
        try database.write { database.add(mark, update: .all) }
    }

    func testFoldersAreDecidedByTheirMarksAndNames() throws {
        for name in ["Plain", "Marked.zzqx", "Unmarked.zzqx", "Held.app", "Open.app", "Note.rtfd", "Folder.rtfd"] {
            addFolder(name)
        }
        try mark(RealmServerBundle(ocId: "id-Marked.zzqx"))
        try mark(RealmPackageModeApp(ocId: "id-Held.app"))
        try mark(RealmPlainFolderPackage(ocId: "id-Folder.rtfd"))

        let expected = [
            "Plain": false, "Marked.zzqx": true, "Unmarked.zzqx": false, "Held.app": true,
            "Open.app": false, "Note.rtfd": true, "Folder.rtfd": false,
        ]
        var packages = PresentedPackages(dbManager: Self.dbManager, homeUrl: files)

        for (name, isPackage) in expected {
            // The folder inside is asked first, so the answer for the one above it comes from the same walk.
            XCTAssertEqual(packages.containsOrIs(folderUrl: "\(files)/\(name)/a/b"), isPackage, name)
            XCTAssertEqual(packages.containsOrIs(folderUrl: "\(files)/\(name)"), isPackage, name)
            XCTAssertEqual(packages.containsOrIs(folderUrl: "\(files)/\(name)/a/c"), isPackage, name)
        }
        XCTAssertTrue(packages.containsOrIs(folderUrl: files + "/Plain/Note.rtfd/a"))
        XCTAssertFalse(packages.containsOrIs(folderUrl: files + "/Plain"), "A package inside a folder says nothing about it")
        XCTAssertFalse(packages.containsOrIs(folderUrl: files))
    }

    func testMarkedFolderIsFoundWhateverTheNormalisationOfItsName() throws {
        let composed = "Caf\u{E9}.zzqx"
        addFolder(composed)
        try mark(RealmServerBundle(ocId: "id-" + composed))
        var packages = PresentedPackages(dbManager: Self.dbManager, homeUrl: files)

        XCTAssertTrue(packages.containsOrIs(folderUrl: files + "/" + composed.decomposedStringWithCanonicalMapping + "/a"))
    }

    /// A step without an entry or icon would show no badge at all.
    func testEveryUploadStepHasItsBadge() throws {
        let macOSX = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let extensionPlist = try String(contentsOf: macOSX.appendingPathComponent("NextcloudIntegration/FileProviderExt/Info.plist"), encoding: .utf8)
        let appPlist = try String(contentsOf: macOSX.appendingPathComponent("../../cmake/modules/MacOSXBundleInfo.plist.in"), encoding: .utf8)

        for percent in stride(from: 0, to: 100, by: BundleUploadTracker.percentStep) {
            XCTAssertTrue(extensionPlist.contains(".FileProviderExt.uploading-\(percent)<"), "\(percent)")
            XCTAssertTrue(extensionPlist.contains(".decoration.uploading-\(percent)<"), "\(percent)")
            XCTAssertTrue(appPlist.contains(".decoration.uploading-\(percent)<"), "\(percent)")
            XCTAssertTrue(appPlist.contains("<string>Uploading-\(percent).icns<"), "\(percent)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: macOSX.appendingPathComponent("Uploading-\(percent).icns").path), "\(percent)")
        }
    }
}
