//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

//
//  Reproducing tests for "server-side changes intermittently do not surface in the
//  macOS File Provider domain". See the investigation plan
//  (i-frequently-receive-reports-clever-karp).
//
//  Background
//  ----------
//  When the main app learns of a remote change (notify_push fileId / files signal, or
//  root-ETag polling) it ultimately calls `notifyChange()`, which signals ONLY the
//  `.workingSet` enumerator. So the working-set change path is the only extension code a
//  push/poll signal drives. That path is:
//
//      enumerateChanges(.workingSet)
//        -> scanMaterialisedItemsForRemoteChanges()  // PROPFINDs every *materialized* item,
//                                                    // writes fresh metadata + syncTime to the DB
//        -> pendingWorkingSetChanges(since: anchor)  // re-derives the report from the DB by
//                                                    // `syncTime > anchorDate` (+ a child scan)
//        -> observer.didUpdate / didDeleteItems
//
//  These tests mutate the mock "server" and then run the *real* working-set path, asserting
//  the change reaches `MockChangeObserver`. The header comment of each test records which
//  suspect (S1/S2/S4) it probes.
//
//  Three of them reproduced real silent-drops in the enumerator/DB change-derivation logic and
//  now pass after the fixes (see inline "Regression guard (Sx)" notes):
//    - S1/S2: `scanMaterialisedItemsForRemoteChanges` now returns the changes it discovers (reported
//      directly) and recurses into changed subdirectories, instead of relying on the lossy
//      `syncTime`-based reconstruction in `pendingWorkingSetChanges`.
//    - S4: `isInSameDatabaseStoreableRemoteState` now also compares `size`.
//
//  None of these tests require any test-only mock changes.
//

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import RealmSwift
@testable import TestInterface
import XCTest

/// Thread-safe collector for the remote paths a working-set scan issues PROPFINDs for. The mock's
/// `enumerateCallHandler` may run off the test's thread, so guard the storage with a lock.
private final class EnumeratePathRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func add(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(path)
    }

    var paths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class RemoteChangePropagationTests: NextcloudFileProviderKitTestCase {
    static let account = Account(
        user: "testUser", id: "testUserId", serverUrl: "https://mock.nc.com", password: "abcd"
    )

    static let dbManager = FilesDatabaseManager(
        account: account,
        databaseDirectory: makeDatabaseDirectory(),
        fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("test"),
        log: FileProviderLogMock()
    )

    // Seeded rows are stamped well before the anchor so they do not spuriously match the
    // `syncTime > anchorDate` window; the working-set scan stamps fresh rows at "now".
    let oldSyncTime = Date(timeIntervalSinceNow: -600) // 10 minutes ago
    let anchorDate = Date(timeIntervalSinceNow: -300) // 5 minutes ago

    var rootItem: MockRemoteItem!

    override func setUp() {
        super.setUp()
        let database = Self.dbManager.ncDatabase()
        try! database.write {
            database.deleteAll()
        }
        rootItem = MockRemoteItem.rootItem(account: Self.account)
        Self.dbManager.workingSetScanMemory.reset()
        Self.dbManager.itemJobActivity.setRunningJobCount(0)
    }

    // MARK: - Helpers

    /// Seed a DB row from `item`'s *current* state, with explicit materialization flags and a
    /// pre-anchor `syncTime`. Call this BEFORE mutating the mock item's `versionIdentifier`, so the
    /// DB holds the "old" state and the mock returns the "new" state on the next PROPFIND.
    @discardableResult
    private func seed(
        _ item: MockRemoteItem,
        downloaded: Bool = false,
        visitedDirectory: Bool = false,
        syncTime: Date? = nil
    ) -> SendableItemMetadata {
        var metadata = item.toItemMetadata(account: Self.account)
        metadata.downloaded = downloaded
        metadata.visitedDirectory = visitedDirectory
        metadata.syncTime = syncTime ?? oldSyncTime
        Self.dbManager.addItemMetadata(metadata)
        return metadata
    }

    private func seedSplitDAVFilesRoot() {
        let account = Self.account
        rootItem.identifier = "server-root"
        rootItem.name = account.id
        rootItem.parent = MockRemoteItem(
            identifier: "files-collection",
            name: "files",
            remotePath: account.serverUrl + String(Account.webDavFilesUrlSuffix.dropLast()),
            directory: true,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        seed(rootItem, visitedDirectory: true)
    }

    private func makeFolder(name: String, parent: MockRemoteItem, etag: String) -> MockRemoteItem {
        let folder = MockRemoteItem(
            identifier: name,
            versionIdentifier: etag,
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: true,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        folder.parent = parent
        parent.children.append(folder)
        return folder
    }

    private func makeFile(
        name: String, parent: MockRemoteItem, etag: String, data: Data = Data([1, 2, 3])
    ) -> MockRemoteItem {
        let file = MockRemoteItem(
            identifier: name,
            versionIdentifier: etag,
            name: name,
            remotePath: parent.remotePath + "/" + name,
            data: data,
            account: Self.account.ncKitAccount,
            username: Self.account.username,
            userId: Self.account.id,
            serverUrl: Self.account.serverUrl
        )
        file.parent = parent
        parent.children.append(file)
        return file
    }

    private func runWorkingSetChanges(
        _ remoteInterface: MockRemoteInterface, since date: Date? = nil
    ) async throws -> MockChangeObserver {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: Enumerator.syncAnchor(at: date ?? anchorDate))
        return observer
    }

    private func reportedIds(_ observer: MockChangeObserver) -> Set<String> {
        Set(observer.changedItems.map(\.itemIdentifier.rawValue))
    }

    // MARK: - Tests

    func testWorkingSetItemsOmitTheServerIdentifierForTheFilesRoot() async throws {
        let database = Self.dbManager.ncDatabase()
        defer { withExtendedLifetime(database) {} }
        seedSplitDAVFilesRoot()
        let folder = makeFolder(name: Self.account.id, parent: rootItem, etag: "folder-v1")
        seed(folder, visitedDirectory: true)

        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remote,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockEnumerationObserver(enumerator: enumerator)
        observer.suggestedPageSize = 1
        try await observer.enumerateItems()

        XCTAssertEqual(observer.items.map(\.itemIdentifier.rawValue), [folder.identifier])
        XCTAssertEqual(observer.items.first?.parentItemIdentifier, .rootContainer)
        XCTAssertEqual(remote.readOperationCount, 0)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: rootItem.identifier)?.visitedDirectory, true)
    }

    func testWorkingSetChangesOmitTheServerIdentifierForTheFilesRoot() async throws {
        let database = Self.dbManager.ncDatabase()
        defer { withExtendedLifetime(database) {} }
        seedSplitDAVFilesRoot()
        let parent = makeFolder(name: "Test", parent: rootItem, etag: "test-v1")
        let folder = makeFolder(name: "e2eetests", parent: parent, etag: "folder-v1")
        let file = makeFile(name: "report.txt", parent: folder, etag: "file-v1")
        seed(parent, visitedDirectory: true)
        seed(folder, visitedDirectory: true)
        seed(file, downloaded: true)
        rootItem.versionIdentifier = "root-v2"
        file.versionIdentifier = "file-v2"
        file.modificationDate = Date()

        let remote = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remote)

        let changedFile = observer.changedItems.first { $0.itemIdentifier.rawValue == file.identifier } as? Item
        XCTAssertEqual(changedFile?.metadata.etag, "file-v2")
        XCTAssertFalse(reportedIds(observer).contains(rootItem.identifier))
        XCTAssertEqual(observer.finishes.last?.moreComing, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: rootItem.identifier)?.etag, "root-v2")
    }

    /// Baseline (sanity): a downloaded (materialized) file that changed on the server is reported.
    /// Materialized files are PROPFIND'd at `.target` depth and re-stamped every scan, so this is
    /// expected to PASS — it confirms the harness and the happy path.
    func testMaterializedFileChangeIsReported() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let file = makeFile(name: "itemA", parent: folder, etag: "itemA-v1")

        seed(folder, visitedDirectory: true)
        seed(file, downloaded: true) // materialized

        // Server-side change to the materialized file.
        file.versionIdentifier = "itemA-v2"
        file.modificationDate = Date()

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            reportedIds(observer).contains(file.identifier),
            "A materialized file changed on the server must be reported as updated."
        )
    }

    /// Regression for ticket 96101301: an app "safe save" (create -> delete -> recreate) rotates the
    /// ocId, so one logical path ends up with a stale ghost row (gone from the server) beside the live,
    /// recreated file. During the working-set scan the parent depth-1 read reconciles the stale ocId as
    /// gone and the scan persists that tombstone via `addItemMetadata`. Before the fix, the tombstone's
    /// `evictLogicalDuplicates` soft-deleted the LIVE sibling, and both ocIds were reported deleted — so
    /// the freshly saved file vanished from Finder even though it was live on the server. The live row
    /// must survive and be reported updated (not deleted); the genuinely-gone ghost must still be
    /// reported deleted.
    func testAtomicSaveRecreateDoesNotDeleteLiveItemFromWorkingSet() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        // The live, recreated file that currently exists on the server at this path.
        let liveFile = makeFile(name: "TEST 1.pdf", parent: folder, etag: "pdf-v1")

        seed(folder, visitedDirectory: true)
        seed(liveFile, downloaded: true) // materialized live file

        // Seed a stale ghost row at the SAME logical address (same serverUrl + fileName) but a
        // different ocId, NOT present on the mock server. `uploaded == true` so the depth-1 read's
        // delete reconciliation considers it. This stands in for the first "safe save" write whose
        // ocId the server rotated away.
        let storedLive = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: liveFile.identifier))
        let realm = Self.dbManager.ncDatabase()
        let ghost = RealmItemMetadata()
        ghost.ocId = "staleGhost"
        ghost.account = Self.account.ncKitAccount
        ghost.updateLocation(serverUrl: storedLive.serverUrl, fileName: storedLive.fileName)
        ghost.uploaded = true
        ghost.syncTime = oldSyncTime
        try realm.write { realm.add(ghost) }

        // The live file also changed on the server (the recreate), so it is a genuine update.
        liveFile.versionIdentifier = "pdf-v2"
        liveFile.modificationDate = Date()

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)

        // The live row must NOT be soft-deleted by the ghost's eviction (primary regression guard).
        let liveAfter = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: liveFile.identifier))
        XCTAssertFalse(
            liveAfter.deleted,
            "The live recreated file must not be soft-deleted when the stale ghost's tombstone is persisted."
        )

        let deletedIds = Set(observer.deletedItemIdentifiers.map(\.rawValue))
        XCTAssertFalse(
            deletedIds.contains(liveFile.identifier),
            "The live recreated file must not be reported deleted to the framework."
        )
        XCTAssertTrue(
            reportedIds(observer).contains(liveFile.identifier),
            "The live recreated file must be reported as an update."
        )
        XCTAssertTrue(
            deletedIds.contains("staleGhost"),
            "The genuinely-gone stale ocId must still be reported deleted."
        )
    }

    /// A delivered deletion must remain durable until the framework acknowledges the finished batch.
    /// The first observer is paused immediately before its finish callback returns; a second
    /// enumerator using the original anchor must then receive the same downloaded and placeholder
    /// deletions instead of seeing an already-consumed queue.
    func testWorkingSetDeletionIsReplayedUntilObserverAcknowledges() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let downloaded = makeFile(name: "downloaded", parent: folder, etag: "downloaded-v1")
        let placeholder = makeFile(name: "placeholder", parent: folder, etag: "placeholder-v1")

        seed(folder, visitedDirectory: true)
        seed(downloaded, downloaded: true)
        seed(placeholder)

        folder.children = []

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let inputAnchor = Enumerator.syncAnchor(at: anchorDate)
        let firstEnumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let firstObserver = MockChangeObserver(enumerator: firstEnumerator)
        let finishEntered = expectation(description: "First observer reaches the acknowledgement boundary")
        let releaseFinish = DispatchSemaphore(value: 0)
        firstObserver.beforeFinishEnumeratingChanges = {
            finishEntered.fulfill()
            _ = releaseFinish.wait(timeout: .distantFuture)
        }
        defer { releaseFinish.signal() }

        firstEnumerator.enumerateChanges(for: firstObserver, from: inputAnchor)

        await fulfillment(of: [finishEntered], timeout: 5)
        XCTAssertEqual(
            Set(firstObserver.deletedItemIdentifiers.map(\.rawValue)),
            Set([downloaded.identifier, placeholder.identifier])
        )

        let secondEnumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let secondObserver = MockChangeObserver(enumerator: secondEnumerator)
        let expectedDeletedIds = Set([downloaded.identifier, placeholder.identifier])
        let replayExpectation = expectation(description: "Second observer receives the replayed deletions")
        let secondFinishExpectation = expectation(description: "Second observer finishes the replayed batch")
        secondObserver.didDeleteItemsHandler = { identifiers in
            if Set(identifiers.map(\.rawValue)) == expectedDeletedIds {
                replayExpectation.fulfill()
            }
        }
        secondObserver.beforeFinishEnumeratingChanges = {
            secondFinishExpectation.fulfill()
        }
        // The first observer deliberately blocks the main actor until its acknowledgement is released.
        // Start the replacement enumerator from a background queue so it can observe the durable pending
        // batch while that callback is still blocked, matching File Provider's independent callbacks.
        DispatchQueue.global().async {
            secondEnumerator.enumerateChanges(for: secondObserver, from: inputAnchor)
        }

        await fulfillment(of: [replayExpectation], timeout: 5)

        XCTAssertNil(secondObserver.error)
        XCTAssertEqual(
            Set(secondObserver.deletedItemIdentifiers.map(\.rawValue)),
            Set([downloaded.identifier, placeholder.identifier]),
            "An interrupted delivery must be replayed from the original anchor."
        )

        let cleanupExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                Self.dbManager.itemMetadata(ocId: downloaded.identifier) == nil
                    && Self.dbManager.itemMetadata(ocId: placeholder.identifier) == nil
            },
            object: NSObject()
        )
        releaseFinish.signal()

        await fulfillment(of: [cleanupExpectation, secondFinishExpectation], timeout: 5)
        XCTAssertNil(firstObserver.error)
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: downloaded.identifier))
        XCTAssertNil(Self.dbManager.itemMetadata(ocId: placeholder.identifier))
    }

    /// Scenario A (S1/S2 control): a NON-materialized file changed inside a visited (materialized)
    /// folder, AND the folder's ETag is bumped too (a well-behaved server propagates child changes
    /// up to the parent's ETag). Expected to PASS — the parent's bumped `syncTime` lets the child
    /// scan in `pendingWorkingSetChanges` pick up the changed child.
    func testChangedChildSurfacesWhenParentEtagAlsoBumped() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let file = makeFile(name: "itemA", parent: folder, etag: "itemA-v1")

        seed(folder, visitedDirectory: true)
        seed(file, downloaded: false) // NOT materialized

        // Child changed; parent ETag bumped to reflect it (well-behaved server).
        file.versionIdentifier = "itemA-v2"
        file.modificationDate = Date()
        folder.versionIdentifier = "folder-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            reportedIds(observer).contains(file.identifier),
            "A changed child in a visited folder should be reported when the parent ETag is bumped."
        )
    }

    /// Scenario B (S1/S2): same as A but the parent folder's ETag is NOT bumped. This probes how
    /// strongly the working-set report depends on the parent directory's `syncTime` being advanced.
    /// The change is written to the DB by `scanMaterialisedItemsForRemoteChanges` but
    /// `pendingWorkingSetChanges` only scans children of directories that are themselves in the
    /// materialized-and-changed set — so a non-materialized child whose parent did not change may be
    /// dropped. Asserts the desired behaviour (child reported); a FAILURE documents the dependency.
    func testChangedChildSurfacesWhenParentEtagUnchanged() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let file = makeFile(name: "itemA", parent: folder, etag: "itemA-v1")

        seed(folder, visitedDirectory: true)
        seed(file, downloaded: false) // NOT materialized

        // Child changed; parent ETag deliberately left unchanged.
        file.versionIdentifier = "itemA-v2"
        file.modificationDate = Date()

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        // Regression guard (S1/S2): the changed child is now reported because
        // scanMaterialisedItemsForRemoteChanges returns it directly, rather than being gated on the
        // parent folder's syncTime via pendingWorkingSetChanges.
        XCTAssertTrue(
            reportedIds(observer).contains(file.identifier),
            "A changed non-materialized child should surface even if the parent folder ETag did not change."
        )
    }

    /// Scenario C (S1 headline — bounded recursion): a change to a grandchild file under a NON-visited
    /// subdirectory of a visited folder. `scanMaterialisedItemsForRemoteChanges` reads the visited
    /// folder only at depth 1, so it sees the changed subdirectory but not the grandchild. The fix
    /// enqueues the changed subdirectory and scans it — BUT only because the subtree contains a
    /// materialised item (a downloaded sibling `anchor`), which is what makes the working set care
    /// about it. So the grandchild's change is discovered, persisted and reported rather than dropped
    /// behind the depth-1 read. The companion test below proves the complementary bound: a changed
    /// subtree with NOTHING materialised inside is deliberately NOT crawled.
    func testDeepChangeUnderNonVisitedSubfolderWithMaterializedDescendantIsReported() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let childFolder = makeFolder(name: "childFolder", parent: folder, etag: "child-v1")
        let grandchild = makeFile(name: "itemX", parent: childFolder, etag: "itemX-v1")
        // A downloaded (materialized) sibling makes `childFolder`'s subtree part of the working set,
        // so the scan is allowed to descend into the changed `childFolder`.
        let anchor = makeFile(name: "anchor", parent: childFolder, etag: "anchor-v1")

        seed(folder, visitedDirectory: true) // materialized
        seed(childFolder, visitedDirectory: false) // NOT materialized, but known in DB
        seed(grandchild, downloaded: false) // NOT materialized, but known in DB
        seed(anchor, downloaded: true) // materialized descendant — justifies descent

        // Well-behaved server: every ancestor ETag bumped along with the grandchild's change.
        grandchild.versionIdentifier = "itemX-v2"
        grandchild.modificationDate = Date()
        childFolder.versionIdentifier = "child-v2"
        folder.versionIdentifier = "folder-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        // Regression guard (S1 headline): scanMaterialisedItemsForRemoteChanges enqueues the changed
        // subfolder (its subtree holds a materialised item) and scans it, so the grandchild surfaces.
        XCTAssertTrue(
            reportedIds(observer).contains(grandchild.identifier),
            "A change to a grandchild under a non-visited subfolder with a materialized descendant should surface."
        )
    }

    /// Scenario D (PROPFIND-storm guard): a sibling subtree that the server reports as changed (its
    /// ETag bubbled up) but which the user NEVER opened — nothing inside it is materialised, and its
    /// children are brand new on the server. `scanMaterialisedItemsForRemoteChanges` must report the
    /// sibling directory's own change but must NOT recurse into it; otherwise a single working-set
    /// signal on a freshly activated / sparse domain walks entire never-visited subtrees (observed:
    /// ~1700 PROPFINDs to depth 7 from one push). Verifies no enumerate call is ever issued into the
    /// sibling subtree and that its never-enumerated descendants are not reported.
    func testChangedUnmaterializedSiblingSubtreeIsNotCrawled() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")

        // A `Talk`-like sibling: known in the DB (it was listed when `folder`'s parent was enumerated)
        // but never visited, so nothing under it is materialized.
        let siblingFolder = makeFolder(name: "SiblingFolder", parent: folder, etag: "sibling-v1")
        // Children that exist on the server but have never been enumerated -> no DB rows -> classified
        // NEW; these are exactly what the old code crawled into.
        let newSub = makeFolder(name: "NewSub", parent: siblingFolder, etag: "newsub-v1")
        let newLeaf = makeFile(name: "newLeaf", parent: newSub, etag: "newleaf-v1")

        seed(folder, visitedDirectory: true) // materialized -> seeds the scan
        seed(siblingFolder, visitedDirectory: false) // known but NOT materialized
        // newSub / newLeaf intentionally NOT seeded -> NEW on the next read.

        // Server bumps the sibling's ETag (a change happened somewhere inside it).
        siblingFolder.versionIdentifier = "sibling-v2"
        folder.versionIdentifier = "folder-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Record every path the scan issues a PROPFIND for.
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)
        let enumeratedPaths = recorder.paths

        XCTAssertNil(observer.error)

        // Sanity: the materialized folder itself is scanned at depth 1.
        XCTAssertTrue(
            enumeratedPaths.contains { $0.hasSuffix("/folder") },
            "The materialized folder should be read."
        )
        // The bound: the unmaterialized sibling subtree is never crawled.
        XCTAssertFalse(
            enumeratedPaths.contains { $0.contains("/SiblingFolder") },
            "A changed-but-unmaterialized sibling subtree must not be PROPFIND'd (storm guard)."
        )
        // Its never-enumerated descendants are therefore not reported.
        XCTAssertFalse(
            reportedIds(observer).contains(newSub.identifier),
            "A never-visited NEW subdirectory must not surface in the working set."
        )
        XCTAssertFalse(
            reportedIds(observer).contains(newLeaf.identifier),
            "A never-visited NEW leaf must not surface in the working set."
        )
        // The sibling directory's OWN change is still reported — we report the change to the known
        // item, we just do not crawl its contents.
        XCTAssertTrue(
            reportedIds(observer).contains(siblingFolder.identifier),
            "The changed (known) sibling directory's own update should still be reported."
        )
    }

    /// A library that was a plain folder before it became a package keeps materialised rows inside it. The system
    /// never lists a package, so the scan must not read or report anything in there, only the package itself.
    func testScanDoesNotLookInsidePackages() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let package = makeFolder(name: "Note.rtfd", parent: folder, etag: "package-v1")
        let inner = makeFolder(name: "Pictures", parent: package, etag: "inner-v1")
        let innerFile = makeFile(name: "a.png", parent: inner, etag: "a-v1")

        seed(folder, visitedDirectory: true)
        seed(package, visitedDirectory: true) // visited back when it was a plain folder
        seed(inner, visitedDirectory: true)
        seed(innerFile, downloaded: true)

        innerFile.versionIdentifier = "a-v2"
        innerFile.modificationDate = Date()
        inner.versionIdentifier = "inner-v2"
        package.versionIdentifier = "package-v2"
        folder.versionIdentifier = "folder-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, depth, _, _, _, _, _, _ in
            recorder.add(depth == .target ? remotePath : remotePath + " (with children)")
        }

        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertEqual(recorder.paths.filter { $0.contains("Note.rtfd") }, [package.remotePath], "The package is read alone")
        XCTAssertTrue(reportedIds(observer).contains(package.identifier), "The package's own change is reported")
        XCTAssertFalse(reportedIds(observer).contains(inner.identifier))
        XCTAssertFalse(reportedIds(observer).contains(innerFile.identifier))
    }

    /// S4: the change-detection predicate `isInSameDatabaseStoreableRemoteState` keys on ETag (+ a
    /// fixed field set). If a file's content changes but its ETag is unchanged, the predicate treats
    /// it as unchanged and the update is skipped. Real servers bump the ETag on content change, so
    /// this documents the predicate's reliance on a correct ETag rather than a likely field bug.
    func testSameEtagContentChangeIsReported() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let file = makeFile(name: "itemA", parent: folder, etag: "itemA-v1", data: Data([1, 2, 3]))

        seed(folder, visitedDirectory: true)
        seed(file, downloaded: false)

        // Content (and parent ETag) change, but the file's own ETag and date are unchanged.
        file.data = Data([9, 9, 9, 9, 9, 9])
        folder.versionIdentifier = "folder-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        // Regression guard (S4): isInSameDatabaseStoreableRemoteState now also compares `size`, so a
        // content change is detected even if the server returned a stale/unchanged ETag and date.
        XCTAssertTrue(
            reportedIds(observer).contains(file.identifier),
            "A content change should surface; if it does not, the report depends entirely on a correct server ETag."
        )
    }

    /// Headline regression for this fix (nextcloud/desktop#10442): a single unreadable folder must
    /// NOT abort the whole working-set remote-change scan. Two visited folders each hold a changed
    /// downloaded file; one folder's PROPFIND is forced to fail with a non-404 server
    /// error (standing in for a large container timing out — the position the account root occupies in
    /// production, since the scan queue is sorted parent-first). The change in the OTHER folder must
    /// still be discovered and reported. Before the fix `scanMaterialisedItemsForRemoteChanges` `break`ed
    /// on the first failure and silently dropped every later folder's changes (the "files uploaded on
    /// the web never appear" bug). The incomplete scan must also NOT advance the working-set sync point,
    /// so the next signal re-derives and can pick up the folder it could not read this pass.
    func testWorkingSetScanContinuesPastAFailedFolderRead() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        // Both folders are read in the same wave; the name "a" also matches no path below it in the mock's suffix-based error injection.
        let failingFolder = makeFolder(name: "a", parent: rootItem, etag: "a-v1")
        let healthyFolder = makeFolder(name: "zzzzzzzzzz", parent: rootItem, etag: "z-v1")
        let fileInFailing = makeFile(name: "itemA", parent: failingFolder, etag: "itemA-v1")
        let fileInHealthy = makeFile(name: "itemZ", parent: healthyFolder, etag: "itemZ-v1")

        seed(failingFolder, visitedDirectory: true)
        seed(healthyFolder, visitedDirectory: true)
        seed(fileInFailing, downloaded: true)
        seed(fileInHealthy, downloaded: true)

        // Both downloaded files changed on the server.
        fileInFailing.versionIdentifier = "itemA-v2"; fileInFailing.modificationDate = Date()
        fileInHealthy.versionIdentifier = "itemZ-v2"; fileInHealthy.modificationDate = Date()

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        // Force one folder's depth-1 read to fail with a non-404 error (not a deletion).
        remoteInterface.enumerateErrorBySuffix = [
            "/a": NKError(statusCode: 500, fallbackDescription: "Internal Server Error")
        ]
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let inputAnchor = Enumerator.syncAnchor(at: anchorDate)
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: inputAnchor)

        // The scan skips the failing folder and finishes normally (no error surfaced to the framework)…
        XCTAssertNil(observer.error)
        // …and the change in the other folder still surfaces — the core regression.
        XCTAssertTrue(
            reportedIds(observer).contains(fileInHealthy.identifier),
            "A read failure on one folder must not prevent a later folder's change from being reported."
        )
        let enumeratedPaths = recorder.paths
        XCTAssertTrue(
            enumeratedPaths.contains { $0.hasSuffix("/a/itemA") },
            "The scan must go on to the next depth after a failed read, so the failed folder's downloaded file is read on its own. Got: \(enumeratedPaths)"
        )
        XCTAssertFalse(
            enumeratedPaths.contains { $0.hasSuffix("/zzzzzzzzzz/itemZ") },
            "The healthy folder's result must still be merged, and its read covers its file. Got: \(enumeratedPaths)"
        )
        // The incomplete scan must keep the incoming sync anchor rather than advancing to a fresh "now",
        // so the framework does not treat the domain as fully synced past the folder it could not read.
        let finalAnchor = try XCTUnwrap(observer.finishes.last?.anchor)
        XCTAssertEqual(
            finalAnchor.rawValue, inputAnchor.rawValue,
            "An incomplete working-set scan must not advance the working-set sync anchor."
        )
    }

    /// S3 (push gate): on notify_push servers `processFileIdsChanged` signals the working set when at
    /// least one received fileId is locally known (`containsAnyItemMetadata`). The server propagates
    /// a change's ETag up every ancestor to the user's root, so a `notify_file_id` for a newly-created
    /// item also carries its PARENT folder's fileId (and ancestors) — all of which the client has
    /// enumerated. The gate therefore matches and the new item triggers a refresh; it only ignores a
    /// push whose ids are entirely outside the enumerated tree. See nextcloud/desktop#6430.
    func testPushGateMatchesParentFolderOfNewItem() {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        // `MockRemoteItem.identifier` becomes both ocId and fileId; use a numeric id like the server.
        folder.identifier = "1234"
        seed(folder, visitedDirectory: true)

        // A new child of folder 1234 has an id the client has never seen, but the server's parent-etag
        // propagation means the push also carries the known parent folder id 1234 — so the gate matches
        // and the new child is not dropped.
        XCTAssertTrue(
            Self.dbManager.containsAnyItemMetadata(fileIds: ["1234", "9001"]),
            "A push carrying the (known) parent folder id must pass the gate so the new child surfaces."
        )
        // A push whose ids are all outside the enumerated tree affects nothing the working set tracks.
        XCTAssertFalse(
            Self.dbManager.containsAnyItemMetadata(fileIds: ["9001", "9002"]),
            "A push with no locally known ids is correctly ignored."
        )
    }

    ///
    /// A notification naming the folders it changed only needs those folders read, so a new item appears without
    /// waiting for every visited folder of a large account. Changes elsewhere are left to the next full scan.
    ///
    func testNotificationNamingAFolderScansOnlyThatFolder() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)
        let tracker = Self.dbManager.workingSetSignals
        _ = tracker.scanStarted()
        _ = tracker.scanFinished()

        let namedFolder = makeFolder(name: "named", parent: rootItem, etag: "named-v1")
        let otherFolder = makeFolder(name: "other", parent: rootItem, etag: "other-v1")
        seed(namedFolder, visitedDirectory: true)
        seed(otherFolder, visitedDirectory: true)

        let newInNamed = makeFile(name: "newInNamed.jpg", parent: namedFolder, etag: "a-v1")
        let newInOther = makeFile(name: "newInOther.jpg", parent: otherFolder, etag: "b-v1")

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        tracker.recordSignal(folders: [namedFolder.identifier])
        let targeted = try await runWorkingSetChanges(remoteInterface, since: anchorDate)

        XCTAssertNil(targeted.error)
        XCTAssertTrue(reportedIds(targeted).contains(newInNamed.identifier))
        XCTAssertFalse(reportedIds(targeted).contains(newInOther.identifier))
        XCTAssertEqual(recorder.paths, [namedFolder.remotePath], "Only the named folder may be read.")

        // The system's own enumeration, or a notification without folders, scans everything again.
        let full = try await runWorkingSetChanges(remoteInterface, since: anchorDate.addingTimeInterval(1))

        XCTAssertNil(full.error)
        XCTAssertTrue(reportedIds(full).contains(newInOther.identifier))
    }

    func testVisitedDirectoryOcIdsKeepOnlyVisitedFolders() {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let visited = makeFolder(name: "visited", parent: rootItem, etag: "v1")
        let unvisited = makeFolder(name: "unvisited", parent: rootItem, etag: "u1")
        let file = makeFile(name: "file.jpg", parent: visited, etag: "f1")
        seed(visited, visitedDirectory: true)
        seed(unvisited)
        seed(file, downloaded: true)

        var deleted = makeFolder(name: "deleted", parent: rootItem, etag: "d1").toItemMetadata(account: Self.account)
        deleted.visitedDirectory = true
        deleted.deleted = true
        Self.dbManager.addItemMetadata(deleted)

        let fileIds: Set<String> = [visited.identifier, unvisited.identifier, file.identifier, deleted.fileId, "unknown"]
        XCTAssertEqual(Self.dbManager.visitedDirectoryOcIds(fileIds: fileIds), [visited.identifier])
        XCTAssertEqual(Self.dbManager.visitedDirectoryOcIds(fileIds: []), [])
    }

    func testPushWithFileIdsNamesTheVisitedFoldersForTheNextScan() async {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)
        let tracker = Self.dbManager.workingSetSignals
        _ = tracker.scanStarted()
        _ = tracker.scanFinished()

        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        folder.identifier = "1234"
        seed(folder, visitedDirectory: true)

        let provider = FileProviderExtension(domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(UUID().uuidString), displayName: "Test"))
        defer { provider.invalidate() }
        provider.dbManager = Self.dbManager

        // A new item (9001) inside the visited folder 1234: the push carries the ids of both.
        await withCheckedContinuation { continuation in
            provider.processFileIdsChanged([1234, 9001]) { _ in continuation.resume() }
        }
        XCTAssertEqual(tracker.scanStarted(), .folders(["1234"]))
        _ = tracker.scanFinished()

        // A push naming only items without a visited folder among them still asks for a scan of everything.
        await withCheckedContinuation { continuation in
            provider.processFileIdsChanged([5678]) { _ in continuation.resume() }
        }
        let fileOnly = makeFile(name: "known.txt", parent: rootItem, etag: "k1")
        fileOnly.identifier = "4321"
        seed(fileOnly, downloaded: true)
        await withCheckedContinuation { continuation in
            provider.processFileIdsChanged([4321]) { _ in continuation.resume() }
        }
        XCTAssertEqual(tracker.scanStarted(), .everything)
        _ = tracker.scanFinished()
    }

    /// A server that changes a folder's ETag whenever the folder is read (seen with an external storage holding an
    /// unreadable folder) announces each of our reads with a push. Without a cooldown every such echo started another
    /// targeted scan of the same folder, about every 2.5 s.
    func testPushEchoOfAJustScannedFolderIsHeldBack() async {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)
        let tracker = Self.dbManager.workingSetSignals
        _ = tracker.scanStarted()
        _ = tracker.scanFinished()
        _ = tracker.releaseHeldBackFolders()

        let folder = makeFolder(name: "echoing", parent: rootItem, etag: "echo-v1")
        folder.identifier = "2468"
        seed(folder, visitedDirectory: true)
        let quiet = makeFolder(name: "quiet", parent: rootItem, etag: "quiet-v1")
        quiet.identifier = "1357"
        seed(quiet, visitedDirectory: true)

        let provider = FileProviderExtension(domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(UUID().uuidString), displayName: "Test"))
        defer { provider.invalidate() }
        provider.dbManager = Self.dbManager

        await withCheckedContinuation { continuation in
            provider.processFileIdsChanged([2468]) { _ in continuation.resume() }
        }
        XCTAssertEqual(tracker.scanStarted(), .folders(["2468"]))

        // The echo of that read arrives during the scan, together with a real change in another folder.
        await withCheckedContinuation { continuation in
            provider.processFileIdsChanged([2468, 1357, 9002]) { _ in continuation.resume() }
        }
        XCTAssertTrue(tracker.scanFinished(), "the change in the other folder still needs a scan")
        XCTAssertEqual(tracker.scanStarted(), .folders(["1357"]))
        XCTAssertFalse(tracker.scanFinished())

        // The held-back folder is requested once its cooldown is over.
        XCTAssertTrue(tracker.releaseHeldBackFolders())
        XCTAssertEqual(tracker.scanStarted(), .folders(["2468"]))
        _ = tracker.scanFinished()
    }

    /// Photos uploaded one after another to the same folder: the push for the second photo arrives while the scan for
    /// the first one runs. That scan found a new file, so the folder must not wait for the cooldown.
    func testPushDuringAScanThatFoundNewFilesIsNotHeldBack() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)
        let tracker = Self.dbManager.workingSetSignals
        _ = tracker.scanStarted()
        _ = tracker.scanFinished()
        _ = tracker.releaseHeldBackFolders()

        let photos = makeFolder(name: "photos", parent: rootItem, etag: "photos-v1")
        seed(photos, visitedDirectory: true)
        let firstPhoto = makeFile(name: "IMG_1.HEIC", parent: photos, etag: "p1-v1")

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateCallHandler = { _, _, _, _, _, _, _, _ in
            // The push for the second photo, while the folder is being read.
            _ = tracker.recordPushSignal(folders: [photos.identifier])
        }

        XCTAssertTrue(tracker.recordPushSignal(folders: [photos.identifier]).signalNow)
        let first = try await runWorkingSetChanges(remoteInterface, since: anchorDate)
        XCTAssertNil(first.error)
        XCTAssertTrue(reportedIds(first).contains(firstPhoto.identifier))

        // The held-back push was released by the scan's own result, not by the cooldown.
        XCTAssertEqual(tracker.scanStarted(), .folders([photos.identifier]))
        // That scan finds the second photo, so the third photo's push is not held back either.
        tracker.scanFoundFileChanges()
        _ = tracker.scanFinished()
        XCTAssertTrue(tracker.recordPushSignal(folders: [photos.identifier]).signalNow, "no cooldown after real changes")
        _ = tracker.scanStarted()
        _ = tracker.scanFinished()
        _ = tracker.releaseHeldBackFolders()
    }

    /// The loop seen with an external storage: each read gives the folder a new ETag and nothing else changes. The
    /// push echoing that read stays held back.
    func testPushDuringAScanThatFoundOnlyFolderETagChangesIsHeldBack() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)
        let tracker = Self.dbManager.workingSetSignals
        _ = tracker.scanStarted()
        _ = tracker.scanFinished()
        _ = tracker.releaseHeldBackFolders()

        let echoing = makeFolder(name: "echoing", parent: rootItem, etag: "echoing-v1")
        let sub = makeFolder(name: "sub", parent: echoing, etag: "sub-v1")
        seed(echoing, visitedDirectory: true)
        seed(sub)
        echoing.versionIdentifier = "echoing-v2"
        sub.versionIdentifier = "sub-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateCallHandler = { _, _, _, _, _, _, _, _ in
            _ = tracker.recordPushSignal(folders: [echoing.identifier])
        }

        XCTAssertTrue(tracker.recordPushSignal(folders: [echoing.identifier]).signalNow)
        let scan = try await runWorkingSetChanges(remoteInterface, since: anchorDate)
        XCTAssertNil(scan.error)
        XCTAssertTrue(reportedIds(scan).contains(sub.identifier))

        XCTAssertEqual(tracker.scanStarted(), .everything, "nothing requested: the echo waits for its cooldown")
        _ = tracker.scanFinished()
        XCTAssertTrue(tracker.releaseHeldBackFolders())
        XCTAssertEqual(tracker.scanStarted(), .folders([echoing.identifier]))
        _ = tracker.scanFinished()
    }

    /// Headline regression for nextcloud/desktop#9688 and #10681: a folder the user creates on the Mac,
    /// then an item created inside it on the server, which stays invisible unless creation marks the
    /// folder visited.
    func testItemCreatedOnServerInLocallyCreatedFolderIsReported() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        // Create the folder the way Finder does, through the extension's create path.
        var folderMetadata = SendableItemMetadata(
            ocId: "folder-id", fileName: "folder", account: Self.account
        )
        folderMetadata.directory = true
        folderMetadata.classFile = NKTypeClassFile.directory.rawValue
        folderMetadata.serverUrl = Self.account.davFilesUrl

        let (createdFolderMaybe, createError) = await Item.create(
            basedOn: Item(
                metadata: folderMetadata,
                parentItemIdentifier: .rootContainer,
                account: Self.account,
                remoteInterface: remoteInterface,
                dbManager: Self.dbManager
            ),
            contents: nil,
            account: Self.account,
            remoteInterface: remoteInterface,
            progress: Progress(),
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        XCTAssertNil(createError)
        let createdFolder = try XCTUnwrap(createdFolderMaybe)

        // The server-side creation inside that folder, with nothing in the subtree materialised.
        let remoteFolder = try XCTUnwrap(rootItem.children.first { $0.name == "folder" })
        let newFile = makeFile(name: "createdOnServer.txt", parent: remoteFolder, etag: "new-v1")

        let observer = try await runWorkingSetChanges(remoteInterface)

        // Assert the user-visible outcome first, so a regression fails on the symptom rather than on
        // the flag that causes it.
        XCTAssertNil(observer.error)
        XCTAssertTrue(
            reportedIds(observer).contains(newFile.identifier),
            "An item created on the server inside a locally created folder must be reported. Reported: \(reportedIds(observer).sorted())"
        )

        // Then the mechanism: creation must record the folder as visited, or the working-set scan has
        // no reason to read it.
        let storedFolder = try XCTUnwrap(
            Self.dbManager.itemMetadata(ocId: createdFolder.itemIdentifier.rawValue)
        )
        XCTAssertTrue(
            storedFolder.visitedDirectory,
            "A locally created folder must be recorded as visited; macOS will not enumerate it again."
        )
    }

    /// The eviction-shaped variant of the same hole: a folder Finder has enumerated whose contents are
    /// all dataless, where a new server-side child must still surface through the depth-1 read.
    func testItemCreatedOnServerInVisitedFolderWithNoMaterialisedContentIsReported() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let existingFile = makeFile(name: "itemA", parent: folder, etag: "itemA-v1")

        seed(folder, visitedDirectory: true) // enumerated once by Finder
        seed(existingFile, downloaded: false) // evicted / never downloaded

        // A new item appears on the server; the parent ETag is deliberately left alone, so discovery
        // cannot lean on the parent looking changed.
        let newFile = makeFile(name: "createdOnServer.txt", parent: folder, etag: "new-v1")

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            reportedIds(observer).contains(newFile.identifier),
            "An item created on the server inside a visited folder must be reported even when nothing in that folder is materialised."
        )
    }

    ///
    /// A trashed folder must not be scanned through the ordinary DAV path, whose 404 the scan would
    /// read as a deletion.
    ///
    func testTrashedFolderIsNotScannedThroughTheRegularDavPath() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let liveFolder = makeFolder(name: "live", parent: rootItem, etag: "live-v1")
        seed(liveFolder, visitedDirectory: true)

        // A folder the user trashed: still visited, not soft-deleted, but living in the trashbin.
        var trashed = makeFolder(name: "gone", parent: rootItem, etag: "gone-v1")
            .toItemMetadata(account: Self.account)
        trashed.ocId = "trashed-folder"
        trashed.visitedDirectory = true
        trashed.deleted = false
        trashed.syncTime = oldSyncTime
        trashed.serverUrl = Self.account.trashUrl
        trashed.apply(fileName: "gone.d1788354069")
        Self.dbManager.addItemMetadata(trashed)
        XCTAssertTrue(trashed.isTrashed, "Precondition: the row must look trashed.")

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)
        let enumeratedPaths = recorder.paths

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            enumeratedPaths.contains { $0.hasSuffix("/live") },
            "Sanity: the live materialised folder is still scanned."
        )
        XCTAssertFalse(
            enumeratedPaths.contains { $0.contains("/trashbin/") },
            "A trashed row must never be PROPFINDed through the regular DAV path. Got: \(enumeratedPaths)"
        )
        XCTAssertNotNil(
            Self.dbManager.itemMetadata(ocId: "trashed-folder"),
            "The trash row must survive the scan; trash reconciliation derives deletions from it."
        )
    }

    ///
    /// A directory's depth-1 read already returns its children's state, so unchanged children must
    /// not be PROPFINDed individually.
    ///
    func testUnchangedChildrenAreCoveredByTheirParentsRead() async throws {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let fileA = makeFile(name: "itemA", parent: folder, etag: "itemA-v1")
        let fileB = makeFile(name: "itemB", parent: folder, etag: "itemB-v1")

        // Folder visited and both files downloaded, so all three seed the scan, with nothing
        // changed on the server.
        seed(folder, visitedDirectory: true)
        seed(fileA, downloaded: true)
        seed(fileB, downloaded: true)

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)
        let enumeratedPaths = recorder.paths

        XCTAssertNil(observer.error)
        XCTAssertTrue(
            enumeratedPaths.contains { $0.hasSuffix("/folder") },
            "The materialised folder is read at depth 1."
        )
        XCTAssertFalse(
            enumeratedPaths.contains { $0.hasSuffix("/folder/itemA") || $0.hasSuffix("/folder/itemB") },
            "Unchanged children are covered by the parent's depth-1 read and must not be read individually. Got: \(enumeratedPaths)"
        )
    }

    /// More folders at one depth than the read window holds must each be read once, and every change in them reported.
    func testWorkingSetScanReadsEveryFolderBeyondTheConcurrencyWindow() async throws {
        let names = (0 ..< 13).map { String(format: "f%02d", $0) }
        var newFiles = [MockRemoteItem]()

        for name in names {
            let folder = makeFolder(name: name, parent: rootItem, etag: "\(name)-v1")
            seed(folder, visitedDirectory: true)
            // Created on the server only, so the folder's read reports it as new.
            newFiles.append(makeFile(name: "new-in-\(name)", parent: folder, etag: "new-v1"))
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }

        let observer = try await runWorkingSetChanges(remoteInterface)
        let enumeratedPaths = recorder.paths

        XCTAssertNil(observer.error)
        for name in names {
            XCTAssertEqual(enumeratedPaths.count(where: { $0.hasSuffix("/" + name) }), 1, "Folder \(name) must be read exactly once. Got: \(enumeratedPaths)")
        }
        let reported = reportedIds(observer)
        for file in newFiles {
            XCTAssertTrue(reported.contains(file.identifier), "\(file.name) must be reported.")
        }
        let finalAnchor = try XCTUnwrap(observer.finishes.last?.anchor)
        XCTAssertNotEqual(
            finalAnchor.rawValue,
            Enumerator.syncAnchor(at: anchorDate).rawValue,
            "A complete scan advances the sync anchor."
        )
    }

    /// Move the downloaded root-level file `f` into the visited root-level folder `A` on the mock server, both read in one wave, with `A`'s read held back so the 404 of `f` is merged first.
    private func moveFileIntoSiblingFolder(writingItsRowFirst: Bool) async throws -> (MockChangeObserver, MockRemoteItem) {
        let folder = makeFolder(name: "A", parent: rootItem, etag: "A-v1")
        let file = makeFile(name: "f", parent: rootItem, etag: "f-v1")
        seed(folder, visitedDirectory: true)
        seed(file, downloaded: true)

        rootItem.children.removeAll { $0 === file }
        file.parent = folder
        file.remotePath = folder.remotePath + "/f"
        folder.children.append(file)
        folder.versionIdentifier = "A-v2"

        var movedRow = file.toItemMetadata(account: Self.account)
        movedRow.downloaded = true
        movedRow.syncTime = oldSyncTime
        let movedRowToWrite = movedRow
        let dbManager = Self.dbManager

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            guard remotePath.hasSuffix("/A") else { return }

            if writingItsRowFirst {
                // Another enumeration of the folder recorded the move after the scan took its snapshot.
                dbManager.addItemMetadata(movedRowToWrite)
            }

            Thread.sleep(forTimeInterval: 0.3)
        }

        return try await (runWorkingSetChanges(remoteInterface), file)
    }

    func testFileMovedIntoASiblingFolderIsReportedAndNotDeleted() async throws {
        let (observer, file) = try await moveFileIntoSiblingFolder(writingItsRowFirst: false)

        XCTAssertNil(observer.error)
        XCTAssertTrue(reportedIds(observer).contains(file.identifier), "The moved file must be reported at its new location.")
        XCTAssertFalse(observer.deletedItemIdentifiers.map(\.rawValue).contains(file.identifier), "A file that moved on the server must not be reported deleted.")
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false)
    }

    /// The listing finds the moved file unchanged because its row already moved, so only that listing shows the file still exists.
    func testFileMovedIntoASiblingFolderIsNotDeletedWhenItsRowAlreadyMoved() async throws {
        let (observer, file) = try await moveFileIntoSiblingFolder(writingItsRowFirst: true)

        XCTAssertNil(observer.error)
        XCTAssertFalse(observer.deletedItemIdentifiers.map(\.rawValue).contains(file.identifier), "A file that a listing in this scan returned must not be reported deleted.")
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.serverUrl, Self.account.davFilesUrl + "/A")
    }

    // MARK: - Items arriving during the scan

    /// Uploading many files made the scan take those for deleted whose upload finished after the server made the listing,
    /// so the system removed them and brought them back without their contents.
    func testFileUploadedWhileItsFolderIsListedIsNotDeleted() async throws {
        let database = Self.dbManager.ncDatabase()
        defer { withExtendedLifetime(database) {} }
        let dbManager = Self.dbManager
        let folder = makeFolder(name: "A", parent: rootItem, etag: "A-v1")
        let gone = makeFile(name: "gone", parent: folder, etag: "gone-v1")
        let uploaded = makeFile(name: "uploaded", parent: folder, etag: "uploaded-v1")
        let movedIn = makeFile(name: "movedIn", parent: rootItem, etag: "movedIn-v1")
        seed(folder, visitedDirectory: true)
        seed(gone, downloaded: true)
        seed(movedIn, downloaded: true)

        // The listing the server answers with has none of the three files.
        folder.children.removeAll()
        folder.versionIdentifier = "A-v2"
        var uploadedRow = uploaded.toItemMetadata(account: Self.account)
        uploadedRow.downloaded = true
        let rowToWrite = uploadedRow

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            guard remotePath.hasSuffix("/A") else { return }
            dbManager.addItemMetadata(rowToWrite)
            dbManager.renameItemMetadata(ocId: "movedIn", newServerUrl: remotePath, newFileName: "movedIn")
        }

        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertEqual(observer.deletedItemIdentifiers.map(\.rawValue), [gone.identifier], "Only the file known before the listing is gone.")
        XCTAssertEqual(dbManager.itemMetadata(ocId: uploaded.identifier)?.deleted, false)
        XCTAssertEqual(dbManager.itemMetadata(ocId: movedIn.identifier)?.deleted, false)

        // A later listing without the files does mean that they were deleted.
        remoteInterface.enumerateCallHandler = nil
        folder.versionIdentifier = "A-v3"
        rootItem.children.removeAll { $0 === movedIn }
        let laterObserver = try await runFollowingWorkingSetChanges(remoteInterface, after: observer)

        XCTAssertNil(laterObserver.error)
        XCTAssertEqual(Set(laterObserver.deletedItemIdentifiers.map(\.rawValue)), [uploaded.identifier, movedIn.identifier])
    }

    /// The listing can be made while the server still stores a file, with a temporary etag, or before an edit is uploaded.
    /// Processed after the upload, it replaced the right version, so the system downloaded the file just uploaded.
    func testOutdatedListingDoesNotReplaceFileUploadedMeanwhile() async throws {
        let database = Self.dbManager.ncDatabase()
        defer { withExtendedLifetime(database) {} }
        let dbManager = Self.dbManager
        let folder = makeFolder(name: "A", parent: rootItem, etag: "A-v1")
        let created = makeFile(name: "created", parent: folder, etag: "created-final")
        let edited = makeFile(name: "edited", parent: folder, etag: "edited-v2")
        let changedOnServer = makeFile(name: "changedOnServer", parent: folder, etag: "changedOnServer-v1")
        var uploadedRows = [created, edited].map { $0.toItemMetadata(account: Self.account) }
        for index in uploadedRows.indices {
            uploadedRows[index].downloaded = true
        }
        let rowsToWrite = uploadedRows

        // The listing has a temporary version of the new file and the old one of the edited file.
        created.versionIdentifier = "created-temporary"
        edited.versionIdentifier = "edited-v1"
        seed(folder, visitedDirectory: true)
        seed(edited, downloaded: true)
        seed(changedOnServer, downloaded: true)
        folder.versionIdentifier = "A-v2"
        changedOnServer.versionIdentifier = "changedOnServer-v2"

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            guard remotePath.hasSuffix("/A") else { return }
            rowsToWrite.forEach { dbManager.addItemMetadata($0) }
        }

        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertTrue(observer.deletedItemIdentifiers.isEmpty)
        XCTAssertEqual(dbManager.itemMetadata(ocId: created.identifier)?.etag, "created-final")
        XCTAssertEqual(dbManager.itemMetadata(ocId: edited.identifier)?.etag, "edited-v2")
        XCTAssertEqual(dbManager.itemMetadata(ocId: changedOnServer.identifier)?.etag, "changedOnServer-v2", "A real change is taken over.")

        // A version from a later listing is a change made on the server.
        remoteInterface.enumerateCallHandler = nil
        folder.versionIdentifier = "A-v3"
        created.versionIdentifier = "created-v2"
        edited.versionIdentifier = "edited-v3"
        let laterObserver = try await runFollowingWorkingSetChanges(remoteInterface, after: observer)

        XCTAssertNil(laterObserver.error)
        XCTAssertEqual(dbManager.itemMetadata(ocId: created.identifier)?.etag, "created-v2")
        XCTAssertEqual(dbManager.itemMetadata(ocId: edited.identifier)?.etag, "edited-v3")
    }

    // MARK: - Folders renamed during the scan

    /// A visited folder `old` holding the downloaded file `f.txt` and the visited folder `sub` with the downloaded
    /// file `g.txt`. The first read of `old` renames it to `new` on the mock server before it is answered.
    private func scanWhileFolderIsRenamed(
        deletingNestedFile: Bool = false, onRename: @escaping @Sendable (_ folderId: String) -> Void
    ) async throws -> (observer: MockChangeObserver, items: [MockRemoteItem], nestedFile: MockRemoteItem) {
        let folder = makeFolder(name: "old", parent: rootItem, etag: "old-v1")
        let file = makeFile(name: "f.txt", parent: folder, etag: "f-v1")
        let sub = makeFolder(name: "sub", parent: folder, etag: "sub-v1")
        let nestedFile = makeFile(name: "g.txt", parent: sub, etag: "g-v1")
        seed(folder, visitedDirectory: true)
        seed(file, downloaded: true)
        seed(sub, visitedDirectory: true)
        seed(nestedFile, downloaded: true)

        let items = [folder, file, sub, nestedFile]
        let oldPath = folder.remotePath
        let newPath = rootItem.remotePath + "/new"
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            guard remotePath.hasSuffix("/old"), folder.name == "old" else { return }

            folder.name = "new"
            for item in items {
                item.remotePath = newPath + item.remotePath.dropFirst(oldPath.count)
            }
            if deletingNestedFile {
                sub.children.removeAll()
            }
            onRename(folder.identifier)
        }

        return try await (runWorkingSetChanges(remoteInterface), items, nestedFile)
    }

    /// The scan reads items at the paths they had when it started. A rename meanwhile makes all of them 404, which
    /// was taken for a deletion, so the system removed the downloaded files of the renamed folder.
    func testFolderRenamedDuringTheScanIsNotDeleted() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)
        let dbManager = Self.dbManager

        let (observer, items, _) = try await scanWhileFolderIsRenamed { folderId in
            _ = dbManager.renameDirectoryAndPropagateToChildren(ocId: folderId, newServerUrl: Self.account.davFilesUrl, newFileName: "new")
        }

        XCTAssertNil(observer.error)
        XCTAssertEqual(observer.deletedItemIdentifiers.map(\.rawValue), [])
        for item in items {
            let row = try XCTUnwrap(dbManager.itemMetadata(ocId: item.identifier))
            XCTAssertFalse(row.deleted, "\(item.name) must be kept.")
            XCTAssertEqual(row.remotePath(), item.remotePath)
        }
        XCTAssertNotEqual(observer.finishes.last?.anchor.rawValue, Enumerator.syncAnchor(at: anchorDate).rawValue, "The scan is complete.")
    }

    func testFileDeletedOnTheServerInAFolderRenamedDuringTheScanIsDeleted() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)
        let dbManager = Self.dbManager

        let (observer, _, nestedFile) = try await scanWhileFolderIsRenamed(deletingNestedFile: true) { folderId in
            _ = dbManager.renameDirectoryAndPropagateToChildren(ocId: folderId, newServerUrl: Self.account.davFilesUrl, newFileName: "new")
        }

        XCTAssertNil(observer.error)
        XCTAssertEqual(observer.deletedItemIdentifiers.map(\.rawValue), [nestedFile.identifier])
    }

    /// The server has completed the move, but the database does not have the new location yet.
    func testFolderStillBeingMovedIsNotDeleted() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)
        let dbManager = Self.dbManager
        let moveToken = dbManager.itemMoveActivity.begin(sourcePath: Self.account.davFilesUrl + "/old")
        defer { dbManager.itemMoveActivity.finish(moveToken) }

        let (observer, items, _) = try await scanWhileFolderIsRenamed { _ in }

        XCTAssertNil(observer.error)
        XCTAssertEqual(observer.deletedItemIdentifiers.map(\.rawValue), [])
        for item in items {
            XCTAssertEqual(dbManager.itemMetadata(ocId: item.identifier)?.deleted, false, "\(item.name) must be kept.")
        }
        XCTAssertEqual(observer.finishes.last?.anchor.rawValue, Enumerator.syncAnchor(at: anchorDate).rawValue, "The items must be checked again.")
    }

    func testFolderTrashedDuringTheScanKeepsItsTrashLocation() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)
        let dbManager = Self.dbManager

        let (observer, items, _) = try await scanWhileFolderIsRenamed { folderId in
            _ = dbManager.renameDirectoryAndPropagateToChildren(ocId: folderId, newServerUrl: Self.account.trashUrl, newFileName: "old")
        }

        XCTAssertNil(observer.error)
        XCTAssertEqual(observer.deletedItemIdentifiers.map(\.rawValue), [])
        for item in items {
            XCTAssertEqual(dbManager.itemMetadata(ocId: item.identifier)?.isTrashed, true, "\(item.name) must stay in the trash.")
        }
    }

    // MARK: - Folders deleted on the server

    /// A visited folder `parent` holding the visited folder `gone`, which holds the downloaded file `f.txt` and the
    /// visited folder `sub` with the downloaded file `g.txt`. On the server `gone` is deleted, and a change
    /// notification names `parent` and `gone`.
    private func deleteVisitedFolderWithDownloadedFiles() -> (parent: MockRemoteItem, gone: MockRemoteItem, file: MockRemoteItem, sub: MockRemoteItem, nestedFile: MockRemoteItem) {
        let tracker = Self.dbManager.workingSetSignals
        _ = tracker.scanStarted()
        _ = tracker.scanFinished()
        _ = tracker.releaseHeldBackFolders()

        let parent = makeFolder(name: "parent", parent: rootItem, etag: "parent-v1")
        let gone = makeFolder(name: "gone", parent: parent, etag: "gone-v1")
        let file = makeFile(name: "f.txt", parent: gone, etag: "f-v1")
        let sub = makeFolder(name: "sub", parent: gone, etag: "sub-v1")
        let nestedFile = makeFile(name: "g.txt", parent: sub, etag: "g-v1")
        seed(rootItem, visitedDirectory: true)
        seed(parent, visitedDirectory: true)
        seed(gone, visitedDirectory: true)
        seed(file, downloaded: true)
        seed(sub, visitedDirectory: true)
        seed(nestedFile, downloaded: true)

        parent.children.removeAll { $0 === gone }
        parent.versionIdentifier = "parent-v2"

        tracker.recordSignal(folders: [parent.identifier, gone.identifier])
        return (parent, gone, file, sub, nestedFile)
    }

    /// The system removes a deleted folder only once it is empty, and asks for each item it still holds in there.
    /// Reporting the folder alone left it on the device for good, because its downloaded files still existed for
    /// the extension and the folder's row was removed after the report.
    func testFolderDeletedOnTheServerIsReportedWithEverythingBelowIt() async throws {
        let (_, gone, file, sub, nestedFile) = deleteVisitedFolderWithDownloadedFiles()

        let observer = try await runWorkingSetChanges(MockRemoteInterface(account: Self.account, rootItem: rootItem))

        XCTAssertNil(observer.error)
        XCTAssertEqual(
            Set(observer.deletedItemIdentifiers.map(\.rawValue)),
            [gone.identifier, file.identifier, sub.identifier, nestedFile.identifier]
        )

        for item in [file, sub, nestedFile] {
            XCTAssertNotEqual(Self.dbManager.itemMetadata(ocId: item.identifier)?.deleted, false, "\(item.name) must no longer exist for the extension.")
        }
    }

    /// An item moved out of the folder before the folder was deleted is listed at its new location by the same scan
    /// and stays.
    func testItemMovedOutOfAFolderDeletedOnTheServerIsNotDeleted() async throws {
        let (parent, gone, file, _, _) = deleteVisitedFolderWithDownloadedFiles()
        gone.children.removeAll { $0 === file }
        file.parent = parent
        file.remotePath = parent.remotePath + "/" + file.name
        parent.children.append(file)

        let observer = try await runWorkingSetChanges(MockRemoteInterface(account: Self.account, rootItem: rootItem))

        XCTAssertNil(observer.error)
        XCTAssertTrue(observer.deletedItemIdentifiers.map(\.rawValue).contains(gone.identifier))
        XCTAssertFalse(observer.deletedItemIdentifiers.map(\.rawValue).contains(file.identifier), "A file the scan found elsewhere must not be reported deleted.")
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false)
    }

    /// A file below the deleted folder still waiting for its upload keeps its row, as local changes are not lost.
    func testFileWithPendingUploadBelowAFolderDeletedOnTheServerIsKept() async throws {
        let (_, gone, file, _, _) = deleteVisitedFolderWithDownloadedFiles()
        var uploading = try XCTUnwrap(Self.dbManager.itemMetadata(ocId: file.identifier))
        uploading.status = Status.inUpload.rawValue
        Self.dbManager.addItemMetadata(uploading)

        let observer = try await runWorkingSetChanges(MockRemoteInterface(account: Self.account, rootItem: rootItem))

        XCTAssertNil(observer.error)
        XCTAssertTrue(observer.deletedItemIdentifiers.map(\.rawValue).contains(gone.identifier))
        XCTAssertFalse(observer.deletedItemIdentifiers.map(\.rawValue).contains(file.identifier))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false)
    }

    ///
    /// Benchmark: a listing with many visited subfolders in an account with many downloaded files. Checking each
    /// subfolder for materialised descendants must not search every materialised item, or a scan of a large
    /// account is bound by that search instead of by the server.
    ///
    func testScanOfManyVisitedSubfoldersIsNotBoundByTheMaterialisedItemSearch() async throws {
        let db = Self.dbManager.ncDatabase(); debugPrint(db)

        let big = makeFolder(name: "big", parent: rootItem, etag: "big-v1")
        seed(big, visitedDirectory: true)
        for index in 0 ..< 1000 {
            let subfolder = makeFolder(name: "sub\(index)", parent: big, etag: "sub\(index)-v1")
            seed(subfolder, visitedDirectory: true)
        }

        let other = makeFolder(name: "other", parent: rootItem, etag: "other-v1")
        seed(other, visitedDirectory: true)
        for index in 0 ..< 6000 {
            seed(makeFile(name: "file\(index).jpg", parent: other, etag: "file\(index)-v1"), downloaded: true)
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let start = ContinuousClock.now
        let observer = try await runWorkingSetChanges(remoteInterface)
        let elapsed = ContinuousClock.now - start

        XCTAssertNil(observer.error)
        // Searching every materialised item per subfolder took 12.6 s here; the lookups take about 1 s.
        XCTAssertLessThan(elapsed, .seconds(5))
    }

    // MARK: - Skipping unchanged folders

    /// A visited folder holding a visited subfolder with a downloaded file, all known to the database.
    private func seedNestedFolders() -> (folder: MockRemoteItem, subfolder: MockRemoteItem, file: MockRemoteItem) {
        let folder = makeFolder(name: "folder", parent: rootItem, etag: "folder-v1")
        let subfolder = makeFolder(name: "sub", parent: folder, etag: "sub-v1")
        let file = makeFile(name: "itemS", parent: subfolder, etag: "itemS-v1")
        seed(folder, visitedDirectory: true)
        seed(subfolder, visitedDirectory: true)
        seed(file, downloaded: true)
        return (folder, subfolder, file)
    }

    /// Run a working-set enumeration from the anchor the previous one finished with, as the system does.
    private func runFollowingWorkingSetChanges(_ remoteInterface: MockRemoteInterface, after previous: MockChangeObserver) async throws -> MockChangeObserver {
        let enumerator = try Enumerator(
            enumeratedItemIdentifier: .workingSet,
            account: Self.account,
            remoteInterface: remoteInterface,
            dbManager: Self.dbManager,
            log: FileProviderLogMock()
        )
        let observer = MockChangeObserver(enumerator: enumerator)
        try await observer.enumerateChanges(from: XCTUnwrap(previous.finishes.last?.anchor))
        return observer
    }

    private func readPaths(of remoteInterface: MockRemoteInterface, during run: () async throws -> MockChangeObserver) async throws -> (MockChangeObserver, [String]) {
        let recorder = EnumeratePathRecorder()
        remoteInterface.enumerateCallHandler = { remotePath, _, _, _, _, _, _, _ in
            recorder.add(remotePath)
        }
        let observer = try await run()
        return (observer, recorder.paths)
    }

    func testScanSkipsSubfolderWhoseETagWasCheckedByAnEarlierScan() async throws {
        _ = seedNestedFolders()
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)

        let (first, firstPaths) = try await readPaths(of: remoteInterface) { try await runWorkingSetChanges(remoteInterface) }
        XCTAssertTrue(firstPaths.contains { $0.hasSuffix("/folder/sub") }, "Without a record, every materialised folder is read. Got: \(firstPaths)")

        let (observer, secondPaths) = try await readPaths(of: remoteInterface) { try await runFollowingWorkingSetChanges(remoteInterface, after: first) }
        XCTAssertNil(observer.error)
        XCTAssertTrue(secondPaths.contains { $0.hasSuffix("/folder") }, "The top materialised folder is still read. Got: \(secondPaths)")
        XCTAssertFalse(
            secondPaths.contains { $0.contains("/folder/sub") },
            "An unchanged subfolder checked by the previous scan, and everything below it, is skipped. Got: \(secondPaths)"
        )
    }

    private func markDeleted(_ items: MockRemoteItem...) {
        for item in items {
            Self.dbManager.deleteItemMetadata(ocId: item.identifier)
        }
    }

    /// Rows wrongly marked deleted hid items the server still has, and nothing on the server changed to have them
    /// listed again.
    func testItemsWronglyMarkedDeletedInUnchangedFoldersComeBack() async throws {
        let (folder, subfolder, file) = seedNestedFolders()
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let first = try await runWorkingSetChanges(remoteInterface)
        markDeleted(subfolder, file)

        let observer = try await runFollowingWorkingSetChanges(remoteInterface, after: first)

        XCTAssertNil(observer.error)
        XCTAssertTrue(reportedIds(observer).isSuperset(of: [subfolder.identifier, file.identifier]))
        XCTAssertEqual(observer.deletedItemIdentifiers, [])
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: subfolder.identifier)?.deleted, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: subfolder.identifier)?.visitedDirectory, true)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.downloaded, true)

        let (_, paths) = try await readPaths(of: remoteInterface) { try await runFollowingWorkingSetChanges(remoteInterface, after: observer) }
        XCTAssertFalse(paths.contains { $0.contains(folder.name + "/" + subfolder.name) }, "Once repaired, unchanged folders are skipped again. Got: \(paths)")
    }

    /// Only the deepest file is marked, so the folders above it are all unchanged and live.
    func testFileWronglyMarkedDeletedBelowSkippedFoldersComesBack() async throws {
        let (_, _, file) = seedNestedFolders()
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let first = try await runWorkingSetChanges(remoteInterface)
        markDeleted(file)

        let observer = try await runFollowingWorkingSetChanges(remoteInterface, after: first)

        XCTAssertNil(observer.error)
        XCTAssertTrue(reportedIds(observer).contains(file.identifier))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false)
    }

    /// The server may have made the listing before our deletion reached it.
    func testItemDeletedDuringAListingStaysDeleted() throws {
        let (_, subfolder, file) = seedNestedFolders()
        let serverUrl = Self.account.davFilesUrl + "/folder/sub"
        let before = Self.dbManager.childrenBeforeListing(ofServerUrl: serverUrl, account: Self.account.ncKitAccount)
        markDeleted(file)

        func list(knownBeforeListing: [String: FilesDatabaseManager.ChildBeforeListing]) {
            _ = Self.dbManager.depth1ReadUpdateItemMetadatas(
                account: Self.account.ncKitAccount,
                serverUrl: serverUrl,
                updatedMetadatas: [subfolder.toItemMetadata(account: Self.account), file.toItemMetadata(account: Self.account)],
                keepExistingDownloadState: true,
                knownBeforeListing: knownBeforeListing
            )
        }

        list(knownBeforeListing: before)
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, true)

        list(knownBeforeListing: Self.dbManager.childrenBeforeListing(ofServerUrl: serverUrl, account: Self.account.ncKitAccount))
        XCTAssertEqual(Self.dbManager.itemMetadata(ocId: file.identifier)?.deleted, false, "Requested after the deletion, a listing with the item means it exists.")
    }

    func testChangeBelowASkippableFolderIsStillFound() async throws {
        let (folder, subfolder, file) = seedNestedFolders()
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let first = try await runWorkingSetChanges(remoteInterface)

        file.versionIdentifier = "itemS-v2"
        file.modificationDate = Date()
        subfolder.versionIdentifier = "sub-v2"
        folder.versionIdentifier = "folder-v2"

        let observer = try await runFollowingWorkingSetChanges(remoteInterface, after: first)
        XCTAssertNil(observer.error)
        XCTAssertTrue(reportedIds(observer).contains(file.identifier), "A changed subfolder is read, so the changed file in it is reported.")
    }

    /// Listing a folder stores the new ETags of its subfolders without reading inside them. The database then holds a
    /// subfolder's current ETag while the changes below it are unknown, so that ETag must not let a scan skip it.
    func testSubfolderETagStoredByAListingDoesNotLetTheScanSkipIt() async throws {
        let (folder, subfolder, file) = seedNestedFolders()
        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let first = try await runWorkingSetChanges(remoteInterface)

        file.versionIdentifier = "itemS-v2"
        file.modificationDate = Date()
        subfolder.versionIdentifier = "sub-v2"
        folder.versionIdentifier = "folder-v2"

        // A listing of `folder` outside the scan recorded the subfolder's new ETag.
        var listedSubfolder = subfolder.toItemMetadata(account: Self.account)
        listedSubfolder.visitedDirectory = true
        listedSubfolder.syncTime = oldSyncTime
        Self.dbManager.addItemMetadata(listedSubfolder)

        let observer = try await runFollowingWorkingSetChanges(remoteInterface, after: first)
        XCTAssertNil(observer.error)
        XCTAssertTrue(reportedIds(observer).contains(file.identifier), "The subfolder is read and its changed file reported.")
    }

    func testFoldersAboveAFailedReadAreNotRecordedAsChecked() async throws {
        let (folder, subfolder, _) = seedNestedFolders()
        let other = makeFolder(name: "other", parent: rootItem, etag: "other-v1")
        seed(other, visitedDirectory: true)

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        remoteInterface.enumerateErrorBySuffix = [
            "/sub": NKError(statusCode: 500, fallbackDescription: "Internal Server Error")
        ]
        _ = try await runWorkingSetChanges(remoteInterface)

        let verified = Self.dbManager.workingSetScanMemory.verifiedEtags
        XCTAssertNil(verified[folder.identifier], "A folder with a failed read below it is not checked.")
        XCTAssertNil(verified[subfolder.identifier], "A folder whose read failed is not checked.")
        XCTAssertEqual(verified[other.identifier], "other-v1", "A folder read without an error is checked.")
        XCTAssertTrue(
            Self.dbManager.workingSetScanMemory.maySkipUnchangedFolders(),
            "A full scan with a failed read still counts, so the next scans do not read everything again."
        )
    }

    func testScanReadsFewerFoldersAtOnceWhileItemRequestsRun() async throws {
        for index in 0 ..< 8 {
            let folder = makeFolder(name: "f\(index)", parent: rootItem, etag: "f\(index)-v1")
            seed(folder, visitedDirectory: true)
        }

        let remoteInterface = MockRemoteInterface(account: Self.account, rootItem: rootItem)
        let lock = NSLock()
        nonisolated(unsafe) var inFlight = 0
        nonisolated(unsafe) var maximum = 0
        remoteInterface.enumerateCallHandler = { _, _, _, _, _, _, _, _ in
            lock.withLock {
                inFlight += 1
                maximum = max(maximum, inFlight)
            }
            Thread.sleep(forTimeInterval: 0.1)
            lock.withLock { inFlight -= 1 }
        }

        Self.dbManager.itemJobActivity.setRunningJobCount(1)
        let observer = try await runWorkingSetChanges(remoteInterface)

        XCTAssertNil(observer.error)
        XCTAssertLessThanOrEqual(lock.withLock { maximum }, ItemJobActivity.busyScanConcurrency)
        XCTAssertEqual(ItemJobActivity().scanConcurrency, ItemJobActivity.idleScanConcurrency)
    }

    func testFullScanIsDueWithoutARecordAndAfterTheInterval() {
        let memory = WorkingSetScanMemory()
        let start = Date()
        XCTAssertFalse(memory.maySkipUnchangedFolders(at: start), "Without a record, a scan reads everything.")

        memory.recordCompletedScan(verified: ["a": "e1"], forgotten: [], wasFullScan: true, at: start)
        XCTAssertTrue(memory.maySkipUnchangedFolders(at: start.addingTimeInterval(60)))
        XCTAssertFalse(
            memory.maySkipUnchangedFolders(at: start.addingTimeInterval(Double(WorkingSetScanMemory.fullScanInterval.components.seconds))),
            "Once the interval has passed, a scan reads everything to catch lock changes."
        )

        memory.recordCompletedScan(verified: ["b": "e2"], forgotten: ["a"], wasFullScan: false, at: start)
        XCTAssertEqual(memory.verifiedEtags, ["b": "e2"])
    }

    func testScanRecordSurvivesARestart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }

        let memory = WorkingSetScanMemory()
        memory.persist(to: url)
        memory.recordCompletedScan(verified: ["a": "e1"], forgotten: [], wasFullScan: true)

        let restarted = WorkingSetScanMemory()
        restarted.persist(to: url)
        XCTAssertEqual(restarted.verifiedEtags, ["a": "e1"])
        XCTAssertTrue(restarted.maySkipUnchangedFolders())
    }

    func testFailedCreationIsForgottenOnceTheServerHasTheItem() {
        let provider = FileProviderExtension(domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(UUID().uuidString), displayName: "Test"))
        defer { provider.invalidate() }
        provider.dbManager = Self.dbManager
        provider.ncAccount = Self.account

        // The system's identifier of a new file whose upload failed, and a failed change of a file the server already had.
        provider.recordItemSyncError(identifier: .init("template-id"), relativePath: "photos/new.jpg", fileName: "new.jpg", operation: .createFile, error: NSFileProviderError(.cannotSynchronize))
        var stillFailing = SendableItemMetadata(ocId: "existing-id", fileName: "old.jpg", account: Self.account)
        stillFailing.serverUrl = Self.account.davFilesUrl + "/photos"
        stillFailing.etag = "e1"
        Self.dbManager.addItemMetadata(stillFailing)
        provider.recordItemSyncError(identifier: .init("existing-id"), relativePath: "photos/old.jpg", fileName: "old.jpg", operation: .modifyContents, error: NSFileProviderError(.cannotSynchronize))

        XCTAssertFalse(provider.pruneResolvedItemSyncErrors(), "Nothing is on the server under the new file's path yet")

        // A listing brings the uploaded file under its server identifier.
        var uploaded = SendableItemMetadata(ocId: "server-id", fileName: "new.jpg", account: Self.account)
        uploaded.serverUrl = Self.account.davFilesUrl + "/photos"
        uploaded.etag = "e2"
        Self.dbManager.addItemMetadata(uploaded)

        XCTAssertTrue(provider.pruneResolvedItemSyncErrors())
        XCTAssertEqual(provider.itemSyncErrors.snapshot().totalCount, 1)
        XCTAssertTrue(provider.itemSyncErrors.snapshot().json.contains("existing-id"), "A failed change of an existing file stays listed")
    }

}
