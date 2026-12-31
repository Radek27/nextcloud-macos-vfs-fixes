//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
@testable import NextcloudFileProviderKit
import XCTest

final class UploadedFilesRefreshTests: XCTestCase {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _batches = [Set<String>]()
        private var _refreshed = [String]()
        var batches: [Set<String>] { lock.withLock { _batches } }
        var refreshed: [String] { lock.withLock { _refreshed } }
        func add(batch: Set<String>) { lock.withLock { _batches.append(batch) } }
        func add(refreshed: String) { lock.withLock { _refreshed.append(refreshed) } }
    }

    private func makeRefresh(_ calls: Calls, snapshots: RemovableFolderSnapshots) -> UploadedFilesRefresh {
        UploadedFilesRefresh(delay: .milliseconds(100)) { ocIds in
            calls.add(batch: ocIds)
            return snapshots.outdated(among: [NSFileProviderItemIdentifier("bundle")])
        } refresh: { folder in
            calls.add(refreshed: folder.rawValue)
            snapshots.record(folder, removable: true) // The system reads the folder again.
        }
    }

    private func waitFor(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Many uploads in a row cost one refresh, and later ones none while the folder already shows the action.
    func testRefreshesAFolderOnceForManyUploads() async {
        let calls = Calls()
        let refresh = makeRefresh(calls, snapshots: RemovableFolderSnapshots())
        let files = Set((0 ..< 50).map { "file-\($0)" })

        for file in files {
            refresh.fileUploaded(ocId: file)
        }
        await waitFor { calls.batches.reduce(Set()) { $0.union($1) } == files }
        refresh.fileUploaded(ocId: "later")
        await waitFor { calls.batches.last == ["later"] }
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(calls.batches.reduce(Set()) { $0.union($1) }, files.union(["later"]))
        XCTAssertEqual(calls.refreshed, ["bundle"])
    }

    /// After the downloads were removed, the folder is handed out without the action, so the next upload refreshes it.
    func testRefreshesAgainAfterTheActionWentAway() async {
        let calls = Calls()
        let snapshots = RemovableFolderSnapshots()
        let refresh = makeRefresh(calls, snapshots: snapshots)

        refresh.fileUploaded(ocId: "a")
        await waitFor { calls.refreshed.count == 1 }
        snapshots.record(NSFileProviderItemIdentifier("bundle"), removable: false)
        refresh.fileUploaded(ocId: "b")
        await waitFor { calls.refreshed.count == 2 }

        XCTAssertEqual(calls.refreshed, ["bundle", "bundle"])
    }
}
