//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import RealmSwift
import TestInterface
import XCTest

///
/// A bundle the system sends as a plain folder shows that its files are being uploaded.
///
/// XCTest rather than Swift Testing: badge identifiers derive from `Bundle.main.bundleIdentifier`, which is only set
/// under the XCTest runner.
///
final class BundleUploadTrackerTests: NextcloudFileProviderKitTestCase {
    private static let account = Account(user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd")
    private static let quietPeriod: TimeInterval = 0.2

    private var defaults: UserDefaults!
    private var suiteName: String!
    private var dbManager: FilesDatabaseManager!

    /// Collects the changes a tracker reports.
    private final class Changes: @unchecked Sendable {
        private let lock = NSLock()
        private var ocIds = [String]()

        func append(_ ocId: String) {
            lock.withLock { ocIds.append(ocId) }
        }

        var all: [String] {
            lock.withLock { ocIds }
        }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "BundleUploadTrackerTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        dbManager = FilesDatabaseManager(account: Self.account, databaseDirectory: Self.makeDatabaseDirectory(), fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"), log: FileProviderLogMock())
        UserDefaults.standard.set(true, forKey: BundleSync.enabledDefaultsKey)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: BundleSync.enabledDefaultsKey)
        UserDefaults.standard.removeObject(forKey: BundleUploadTracker.defaultsKey)
        try await super.tearDown()
    }

    private func makeTracker() -> BundleUploadTracker {
        BundleUploadTracker(quietPeriod: Self.quietPeriod, defaults: defaults)
    }

    private func wait(until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func addFolder(_ name: String, ocId: String, in serverUrl: String = account.davFilesUrl) {
        var metadata = SendableItemMetadata(ocId: ocId, fileName: name, account: Self.account)
        metadata.serverUrl = serverUrl
        metadata.directory = true
        metadata.visitedDirectory = true
        metadata.uploaded = true
        dbManager.addItemMetadata(metadata)
    }

    private func item(_ ocId: String) throws -> Item {
        try Item(metadata: XCTUnwrap(dbManager.itemMetadata(ocId: ocId)), parentItemIdentifier: .rootContainer, account: Self.account, remoteInterface: MockRemoteInterface(account: Self.account), dbManager: dbManager)
    }

    // MARK: - Tracker

    func testReportsTheStartAndTheEndOnce() async {
        let tracker = makeTracker()
        let changes = Changes()

        tracker.begin(ocId: "bundle", onChange: changes.append)
        tracker.begin(ocId: "bundle", onChange: changes.append)
        XCTAssertTrue(tracker.isUploading(ocId: "bundle"))
        XCTAssertFalse(tracker.isUploading(ocId: "other"))
        XCTAssertEqual(changes.all, ["bundle"])

        tracker.end(ocId: "bundle")
        try? await Task.sleep(for: .seconds(Self.quietPeriod * 2))
        XCTAssertTrue(tracker.isUploading(ocId: "bundle"), "one upload is still running")

        tracker.end(ocId: "bundle")
        let isDone = await wait { changes.all.count == 2 }
        XCTAssertTrue(isDone)
        XCTAssertFalse(tracker.isUploading(ocId: "bundle"))
    }

    func testAShortGapBetweenFilesIsNotAnEnd() async {
        let tracker = makeTracker()
        let changes = Changes()

        for _ in 0 ..< 5 {
            tracker.begin(ocId: "bundle", onChange: changes.append)
            tracker.end(ocId: "bundle")
        }
        XCTAssertTrue(tracker.isUploading(ocId: "bundle"))
        XCTAssertEqual(changes.all.count, 1)

        let isDone = await wait { !tracker.isUploading(ocId: "bundle") && changes.all.count == 2 }
        XCTAssertTrue(isDone)
    }

    func testAnEndWithoutAStartChangesNothing() {
        let tracker = makeTracker()
        tracker.end(ocId: "bundle")
        XCTAssertFalse(tracker.isUploading(ocId: "bundle"))
    }

    func testAnUploadCutOffByARestartIsLeftOver() async {
        makeTracker().begin(ocId: "bundle") { _ in }

        let restarted = makeTracker()
        restarted.begin(ocId: "other") { _ in }
        XCTAssertEqual(restarted.takeLeftovers(), ["bundle"])
        XCTAssertEqual(restarted.takeLeftovers(), [])

        restarted.end(ocId: "other")
        let isDone = await wait { !restarted.isUploading(ocId: "other") }
        XCTAssertTrue(isDone)
        XCTAssertEqual(makeTracker().takeLeftovers(), [], "a finished upload leaves nothing")
    }

    // MARK: - Item

    func testUploadingBundleShowsTheBadgeAndANewMetadataVersion() throws {
        let ocId = UUID().uuidString
        addFolder("Film.fcpbundle", ocId: ocId)
        let before = try item(ocId)
        XCTAssertNil(before.decorations)
        let versionBefore = before.itemVersion

        BundleUploadTracker.shared.begin(ocId: ocId) { _ in }
        defer { BundleUploadTracker.shared.end(ocId: ocId) }

        let during = try item(ocId)
        XCTAssertEqual(during.decorations?.map { $0.rawValue.hasSuffix(".uploading") }, [true])
        XCTAssertNotEqual(during.itemVersion.metadataVersion, versionBefore.metadataVersion)
        XCTAssertEqual(during.itemVersion.contentVersion, versionBefore.contentVersion)
    }

    // MARK: - Which bundle

    func testTheOutermostBundleHeldAsAFolderIsFound() {
        let root = Self.account.davFilesUrl
        addFolder("Film.rtfd", ocId: "film")
        addFolder("Event", ocId: "event", in: root + "/Film.rtfd")
        addFolder("Plain", ocId: "plain")

        func found(_ path: String) -> String? {
            BundleSync.folderModeAppIdentifier(of: root + path, account: Self.account, dbManager: dbManager)
        }

        XCTAssertNil(found("/Film.rtfd/Event"), "a package held as a package is uploaded as a whole")
        dbManager.markPackageAsPlainFolder(ocId: "film")
        XCTAssertEqual(found("/Film.rtfd/Event"), "film")
        XCTAssertEqual(found("/Film.rtfd"), "film")
        XCTAssertNil(found("/Plain"))
    }

    // MARK: - Reporting

    func testMarkedItemsAreReportedToTheSystem() {
        addFolder("Film.rtfd", ocId: "film")
        let since = Date()
        XCTAssertFalse(dbManager.pendingWorkingSetChanges(since: since).updated.contains { $0.ocId == "film" })

        XCTAssertTrue(dbManager.markForReporting(ocIds: ["film", "unknown"]))
        XCTAssertTrue(dbManager.pendingWorkingSetChanges(since: since).updated.contains { $0.ocId == "film" })
        XCTAssertFalse(dbManager.markForReporting(ocIds: ["unknown"]))
        XCTAssertFalse(dbManager.markForReporting(ocIds: []))
    }
}
