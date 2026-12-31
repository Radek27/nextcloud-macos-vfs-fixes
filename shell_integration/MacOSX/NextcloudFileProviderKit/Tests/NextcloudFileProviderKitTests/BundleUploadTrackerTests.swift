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
    private static let quietPeriod: Duration = .milliseconds(200)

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
        BundleUploadTracker(quietPeriod: Self.quietPeriod, updateInterval: .milliseconds(10), defaults: defaults)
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

    private func begin(_ tracker: BundleUploadTracker, _ ocId: String = "bundle", bytes: Int64 = 100, progress: Progress = Progress(totalUnitCount: 100), remaining: Int64? = 1000, changes: Changes = Changes()) -> UUID {
        tracker.begin(ocId: ocId, bytes: bytes, progress: progress, measure: { remaining }, onChange: changes.append)
    }

    func testReportsTheStartAndTheEndOnce() async {
        let tracker = makeTracker()
        let changes = Changes()

        let first = begin(tracker, changes: changes)
        let second = begin(tracker, changes: changes)
        XCTAssertNotNil(tracker.status(ocId: "bundle"))
        XCTAssertNil(tracker.status(ocId: "other"))
        let isReported = await wait { changes.all.count == 1 }
        XCTAssertTrue(isReported)

        tracker.end(ocId: "bundle", token: first, succeeded: false)
        try? await Task.sleep(for: Self.quietPeriod * 2)
        XCTAssertNotNil(tracker.status(ocId: "bundle"), "one upload is still running")

        tracker.end(ocId: "bundle", token: second, succeeded: false)
        let isDone = await wait { changes.all.count == 2 }
        XCTAssertTrue(isDone)
        XCTAssertNil(tracker.status(ocId: "bundle"))
    }

    func testAShortGapBetweenFilesIsNotAnEnd() async {
        let tracker = makeTracker()
        for _ in 0 ..< 5 {
            let token = begin(tracker)
            tracker.end(ocId: "bundle", token: token, succeeded: true)
            try? await Task.sleep(for: Self.quietPeriod / 4)
            XCTAssertNotNil(tracker.status(ocId: "bundle"))
        }
        let isDone = await wait { tracker.status(ocId: "bundle") == nil }
        XCTAssertTrue(isDone)
    }

    func testProgressCountsFinishedAndRunningFiles() async {
        let tracker = makeTracker()
        let changes = Changes()

        // 1000 bytes to upload in all.
        let finished = begin(tracker, bytes: 300, changes: changes)
        let isEmpty = await wait { tracker.status(ocId: "bundle")?.percent == 0 }
        XCTAssertTrue(isEmpty)

        let progress = Progress(totalUnitCount: 10)
        let running = begin(tracker, bytes: 400, progress: progress, changes: changes)
        let failed = begin(tracker, bytes: 200, progress: progress, changes: changes)
        tracker.end(ocId: "bundle", token: finished, succeeded: true)
        tracker.end(ocId: "bundle", token: failed, succeeded: false)
        let countsFinished = await wait { tracker.status(ocId: "bundle")?.percent == 30 }
        XCTAssertTrue(countsFinished)

        progress.completedUnitCount = 5
        let countsRunning = await wait { tracker.status(ocId: "bundle")?.percent == 50 }
        XCTAssertTrue(countsRunning)
        let isReported = await wait { changes.all.count == 3 }
        XCTAssertTrue(isReported)

        tracker.end(ocId: "bundle", token: running, succeeded: false)
    }

    func testProgressStaysBelowFullWhileUploading() async {
        let tracker = makeTracker()
        let progress = Progress(totalUnitCount: 100)
        progress.completedUnitCount = 100
        let token = begin(tracker, bytes: 500, progress: progress, remaining: 100)
        let isCapped = await wait { tracker.status(ocId: "bundle")?.percent == 98 }
        XCTAssertTrue(isCapped)
        tracker.end(ocId: "bundle", token: token, succeeded: true)
    }

    func testAnUnknownTotalHasNoPercentage() async {
        let tracker = makeTracker()
        let changes = Changes()
        let token = begin(tracker, remaining: nil, changes: changes)
        let isReported = await wait { changes.all.count == 1 }
        XCTAssertTrue(isReported)
        XCTAssertEqual(tracker.status(ocId: "bundle"), .init(percent: nil))
        tracker.end(ocId: "bundle", token: token, succeeded: true)
    }

    func testAnUploadCutOffByARestartIsLeftOver() async {
        _ = begin(makeTracker())

        let restarted = makeTracker()
        let token = begin(restarted, "other")
        XCTAssertEqual(restarted.takeLeftovers(), ["bundle"])
        XCTAssertEqual(restarted.takeLeftovers(), [])

        restarted.end(ocId: "other", token: token, succeeded: true)
        let isDone = await wait { restarted.status(ocId: "other") == nil }
        XCTAssertTrue(isDone)
        XCTAssertEqual(makeTracker().takeLeftovers(), [], "a finished upload leaves nothing")
    }

    // MARK: - Size

    func testOnlyFilesNotOnTheServerAreMeasured() throws {
        let root = Self.account.davFilesUrl
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).fcpbundle")
        defer { try? FileManager.default.removeItem(at: bundle) }
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Střih"), withIntermediateDirectories: true)
        for (path, size) in [("new", 1), ("Střih/uploaded", 10), ("Střih/changed", 100), ("Střih/failed", 1000)] {
            try Data(count: size).write(to: bundle.appendingPathComponent(path))
        }

        XCTAssertNil(BundleSync.bytesToUpload(inBundleAt: bundle, ocId: "film", dbManager: dbManager))
        addFolder("Film.fcpbundle", ocId: "film")
        for (name, size, isUploaded) in [("uploaded", 10, true), ("changed", 50, true), ("failed", 1000, false)] {
            var file = SendableItemMetadata(ocId: name, fileName: name, account: Self.account)
            file.serverUrl = root + "/Film.fcpbundle/Střih"
            file.size = Int64(size)
            file.uploaded = isUploaded
            dbManager.addItemMetadata(file)
        }

        XCTAssertEqual(BundleSync.bytesToUpload(inBundleAt: bundle, ocId: "film", dbManager: dbManager), 1101)
        XCTAssertNil(BundleSync.bytesToUpload(inBundleAt: bundle.appendingPathComponent("missing"), ocId: "film", dbManager: dbManager))
    }

    // MARK: - Item

    func testUploadingBundleShowsTheProgressAndANewMetadataVersion() async throws {
        let ocId = UUID().uuidString
        addFolder("Film.fcpbundle", ocId: ocId)
        let before = try item(ocId)
        XCTAssertNil(before.decorations)
        let versionBefore = before.itemVersion

        let progress = Progress(totalUnitCount: 100)
        progress.completedUnitCount = 45
        let token = begin(.shared, ocId, bytes: 1000, progress: progress)
        defer { BundleUploadTracker.shared.end(ocId: ocId, token: token, succeeded: true) }

        let during = try item(ocId)
        let isShown = await wait { during.decorations?.first?.rawValue.hasSuffix(".uploading-44") == true }
        XCTAssertTrue(isShown)
        XCTAssertEqual(during.decorations?.count, 1)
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
