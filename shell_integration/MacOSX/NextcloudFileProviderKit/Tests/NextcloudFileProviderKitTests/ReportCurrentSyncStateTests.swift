//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudFileProviderXPC
import UniformTypeIdentifiers
import XCTest

/// Regression coverage for https://github.com/nextcloud/desktop/issues/10053.
///
/// When the main app connects on launch, the extension must report its *current* state — even when
/// it is idle — so the app starts from an accurate status instead of falling back to the misleading
/// "Some files could not be synced!" message. The connect-time report previously went through the
/// edge-triggered `updatedSyncStateReporting(oldActions:)`, which deliberately bails when sync
/// activity has not changed; an idle extension therefore reported nothing at all. `reportCurrentSyncState()`
/// must instead always emit a report.
final class ReportCurrentSyncStateTests: NextcloudFileProviderKitTestCase {
    private func makeExtension() -> FileProviderExtension {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier("test-domain-10053"),
            displayName: "Test"
        )
        return FileProviderExtension(domain: domain)
    }

    /// The fresh-launch case from the bug report: no sync activity, so the resting state is "all good".
    func testReportsFinishedWhenIdle() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy

        ext.reportCurrentSyncState()

        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_FINISHED"])
    }

    func testReportsStartedWhileSyncing() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy
        ext.syncActions.insert(UUID())

        ext.reportCurrentSyncState()

        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_STARTED"])
    }

    func testReportsFailedWhenOnlyErrorsPending() {
        let ext = makeExtension()
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy
        ext.errorActions.insert(UUID())

        ext.reportCurrentSyncState()

        XCTAssertEqual(proxy.reportedSyncStatuses, ["SYNC_FAILED"])
    }

    private final class StubItem: NSObject, NSFileProviderItem {
        var itemIdentifier: NSFileProviderItemIdentifier {
            NSFileProviderItemIdentifier("stub")
        }

        var parentItemIdentifier: NSFileProviderItemIdentifier {
            .rootContainer
        }

        var filename: String {
            "stub.txt"
        }

        var contentType: UTType {
            .plainText
        }
    }

    /// Right after launch the system replays pending creates, edits and deletes before setup has
    /// finished. They are answered `.notAuthenticated` and retried after setup, so they must not
    /// leave the app showing a sync error while it is only connecting.
    private func assertRequestsBeforeSetupAreNotFailures(
        _ ext: FileProviderExtension,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy
        defer { ext.invalidate() }

        let createError = await withCheckedContinuation { continuation in
            _ = ext.createItem(basedOn: StubItem(), fields: [], contents: nil, request: NSFileProviderRequest()) { _, _, _, error in
                continuation.resume(returning: error)
            }
        }
        let modifyError = await withCheckedContinuation { continuation in
            _ = ext.modifyItem(StubItem(), baseVersion: NSFileProviderItemVersion(), changedFields: [], contents: nil, request: NSFileProviderRequest()) { _, _, _, error in
                continuation.resume(returning: error)
            }
        }
        let deleteError = await withCheckedContinuation { continuation in
            _ = ext.deleteItem(identifier: NSFileProviderItemIdentifier("stub"), baseVersion: NSFileProviderItemVersion(), request: NSFileProviderRequest()) { error in
                continuation.resume(returning: error)
            }
        }

        for error in [createError, modifyError, deleteError] {
            XCTAssertEqual((error as? NSFileProviderError)?.code, .notAuthenticated, file: file, line: line)
        }
        XCTAssertTrue(ext.errorActions.isEmpty, file: file, line: line)
        XCTAssertFalse(proxy.reportedSyncStatuses.contains("SYNC_FAILED"), file: file, line: line)
        XCTAssertEqual(proxy.reportedSyncStatuses.last, "SYNC_FINISHED", file: file, line: line)
    }

    func testRequestsBeforeAccountSetupAreNotReportedAsFailures() async {
        await assertRequestsBeforeSetupAreNotFailures(makeExtension())
    }

    /// The account is published before the database is open; opening a large one takes seconds.
    func testRequestsBeforeDatabaseOpensAreNotReportedAsFailures() async {
        let ext = makeExtension()
        ext.ncAccount = Account(user: "user", id: "user", serverUrl: "https://example.invalid", password: "test")
        ext.ignoredFiles = IgnoredFilesMatcher(ignoreList: [], log: FileProviderLogMock())
        await assertRequestsBeforeSetupAreNotFailures(ext)
    }

    private final class ChildItem: NSObject, NSFileProviderItem {
        let itemIdentifier = NSFileProviderItemIdentifier("template-id")
        let parentItemIdentifier: NSFileProviderItemIdentifier
        let filename = "photo.jpg"
        let contentType = UTType.jpeg

        init(parent: String) {
            parentItemIdentifier = NSFileProviderItemIdentifier(parent)
        }
    }

    /// A folder moved to the trash while files were still being copied into it leaves creates that are refused until
    /// the folder is restored. They must not be listed as failed uploads.
    func testCreateInTrashedFolderIsNotReportedAsFailure() async {
        let account = Account(user: "user", id: "user", serverUrl: "https://example.invalid", password: "test")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbManager = FilesDatabaseManager(
            account: account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier(UUID().uuidString),
            log: FileProviderLogMock()
        )
        var trashedFolder = SendableItemMetadata(ocId: "trashed-folder-id", fileName: "trashed-folder", account: account)
        trashedFolder.directory = true
        trashedFolder.serverUrl = account.trashUrl
        dbManager.addItemMetadata(trashedFolder)

        let ext = makeExtension()
        defer { ext.invalidate() }
        let proxy = SyncStatusCapturingAppProxy()
        ext.app = proxy
        ext.ncAccount = account
        ext.ignoredFiles = IgnoredFilesMatcher(ignoreList: [], log: FileProviderLogMock())
        ext.dbManager = dbManager

        func createError(parent: String) async -> Error? {
            await withCheckedContinuation { continuation in
                _ = ext.createItem(basedOn: ChildItem(parent: parent), fields: [], contents: nil, request: NSFileProviderRequest()) { _, _, _, error in
                    continuation.resume(returning: error)
                }
            }
        }

        let unknownParentError = await createError(parent: "unknown-id")
        XCTAssertEqual((unknownParentError as? NSFileProviderError)?.code, .noSuchItem, "The system creates the folder again")
        XCTAssertEqual(ext.itemSyncErrors.snapshot().totalCount, 0, "The system resolves it by itself")

        ext.recordItemSyncError(identifier: NSFileProviderItemIdentifier("template-id"), relativePath: "photo.jpg", fileName: "photo.jpg", operation: .createFile, error: NSFileProviderError(.cannotSynchronize))
        XCTAssertEqual(ext.itemSyncErrors.snapshot().totalCount, 1, "A real failure is listed")
        XCTAssertEqual(proxy.reportedSyncStatuses.last, "SYNC_FAILED")

        let trashedParentError = await createError(parent: trashedFolder.ocId)
        XCTAssertEqual((trashedParentError as? NSFileProviderError)?.code, .cannotSynchronize, "The system retries it once the folder is restored")
        XCTAssertEqual(ext.itemSyncErrors.snapshot().totalCount, 0, "An earlier entry of the item is removed as well")
        XCTAssertEqual(proxy.reportedSyncStatuses.last, "SYNC_FINISHED")
    }

    /// A missing app proxy (main app not running) must be a silent no-op, never a crash.
    func testWithoutProxyDoesNotCrash() {
        let ext = makeExtension()
        ext.reportCurrentSyncState()
    }
}
