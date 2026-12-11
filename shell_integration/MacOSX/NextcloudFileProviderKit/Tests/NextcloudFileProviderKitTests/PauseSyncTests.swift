//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

///
/// Coverage for pausing synchronization of one domain from the app (`ClientCommunicationProtocol.setSyncPaused(_:)`).
///
/// Serialized like the `blockSync` suite: the pause is stored in this process's user defaults.
///
@Suite("Pausing synchronization", .serialized)
struct PauseSyncTests {
    init() {
        UserDefaults.standard.removeObject(forKey: "blockSync")
    }

    private func makeExtension(identifier: String = UUID().uuidString) -> FileProviderExtension {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(identifier), displayName: "Test")
        return FileProviderExtension(domain: domain)
    }

    private func forget(_ fileProviderExtension: FileProviderExtension) {
        UserDefaults.standard.removeObject(forKey: fileProviderExtension.domain.identifier.rawValue)
    }

    @Test("Pausing blocks only the paused domain and is kept for the next extension instance")
    func pauseIsPerDomainAndStored() {
        let identifier = UUID().uuidString
        let paused = makeExtension(identifier: identifier)
        let other = makeExtension()
        defer {
            forget(paused)
            forget(other)
        }

        paused.setSyncPaused(true)
        #expect(paused.blockSync)
        #expect(other.blockSync == false)
        #expect(makeExtension(identifier: identifier).blockSync)

        paused.setSyncPaused(false)
        #expect(paused.blockSync == false)
        #expect(UserDefaults.standard.dictionary(forKey: identifier)?["syncPaused"] == nil)
    }

    @Test("The app hears SYNC_PAUSED while paused and the normal state after resuming")
    func reportsPausedState() {
        let fileProviderExtension = makeExtension()
        defer { forget(fileProviderExtension) }
        let proxy = SyncStatusCapturingAppProxy()
        fileProviderExtension.app = proxy

        fileProviderExtension.setSyncPaused(true)
        #expect(proxy.reportedSyncStatuses.last == "SYNC_PAUSED")

        // Asking again while paused still answers with the pause.
        fileProviderExtension.reportCurrentSyncState()
        #expect(proxy.reportedSyncStatuses.last == "SYNC_PAUSED")

        fileProviderExtension.setSyncPaused(false)
        #expect(proxy.reportedSyncStatuses.last == "SYNC_FINISHED")
    }

    @Test("Pausing cancels the running transfers")
    func pauseCancelsTransfers() {
        let fileProviderExtension = makeExtension()
        defer { forget(fileProviderExtension) }
        let progress = Progress(totalUnitCount: 100)
        let token = fileProviderExtension.transfers.begin(
            identifier: NSFileProviderItemIdentifier("item"),
            relativePath: "a.bin",
            fileName: "a.bin",
            direction: .upload,
            expectedBytes: 100,
            progress: progress
        )

        fileProviderExtension.setSyncPaused(true)

        #expect(progress.isCancelled)
        #expect(fileProviderExtension.transfers.end(token))
        // A transfer cancelled by the pause is retried by the system after resuming, not reported as cancelled by the user.
        #expect((fileProviderExtension.cancelledTransferError() as? NSFileProviderError)?.code == .serverUnreachable)

        fileProviderExtension.setSyncPaused(false)
        #expect((fileProviderExtension.cancelledTransferError() as NSError).code == NSUserCancelledError)
    }

    @Test("A paused domain refuses downloads as unreachable")
    func pausedDomainRefusesFetch() async {
        let fileProviderExtension = makeExtension()
        defer { forget(fileProviderExtension) }
        fileProviderExtension.setSyncPaused(true)

        let error = await withCheckedContinuation { continuation in
            _ = fileProviderExtension.fetchContents(for: .rootContainer, version: nil, request: NSFileProviderRequest()) { _, _, error in
                continuation.resume(returning: error)
            }
        }

        #expect((error as? NSFileProviderError)?.code == .serverUnreachable)
    }
}
