//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

///
/// Coverage for telling the app that the system has stopped asking for working-set changes.
///
@Suite("Reporting stalled remote changes")
struct RemoteChangesStalledReportTests {
    private static let account = Account(user: "user", id: "user", serverUrl: "https://example.invalid", password: "test")

    ///
    /// An extension with an open database and an app proxy which records what is reported.
    ///
    private func makeExtension() -> (FileProviderExtension, SyncStatusCapturingAppProxy) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteChangesStalledReportTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let identifier = NSFileProviderDomainIdentifier(UUID().uuidString)
        let provider = FileProviderExtension(domain: NSFileProviderDomain(identifier: identifier, displayName: "Test"))
        provider.dbManager = FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: identifier,
            log: FileProviderLogMock()
        )
        let proxy = SyncStatusCapturingAppProxy()
        provider.app = proxy
        return (provider, proxy)
    }

    @Test("A signal left unanswered too long is reported as stalled")
    func reportsStalled() throws {
        let (provider, proxy) = makeExtension()
        defer { provider.invalidate() }
        let signals = try #require(provider.dbManager?.workingSetSignals)
        signals.recordSignal(at: .now - WorkingSetSignalTracker.unansweredSignalLimit)

        provider.reportRemoteChangesStalled()

        #expect(proxy.reportedRemoteChangesStalled == [true])
    }

    @Test("A recent signal is reported as not stalled")
    func reportsNotStalled() throws {
        let (provider, proxy) = makeExtension()
        defer { provider.invalidate() }
        let signals = try #require(provider.dbManager?.workingSetSignals)
        signals.recordSignal()

        provider.reportRemoteChangesStalled()

        #expect(proxy.reportedRemoteChangesStalled == [false])
    }

    @Test("The report on connection includes the stalled state")
    func connectionReportIncludesStalledState() throws {
        let (provider, proxy) = makeExtension()
        defer { provider.invalidate() }
        let signals = try #require(provider.dbManager?.workingSetSignals)
        signals.recordSignal(at: .now - WorkingSetSignalTracker.unansweredSignalLimit)

        provider.reportCurrentSyncState()

        #expect(proxy.reportedRemoteChangesStalled == [true])
    }

    @Test("Without a database nothing is reported")
    func nothingWithoutDatabase() {
        let provider = FileProviderExtension(domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(UUID().uuidString), displayName: "Test"))
        defer { provider.invalidate() }
        let proxy = SyncStatusCapturingAppProxy()
        provider.app = proxy

        provider.reportRemoteChangesStalled()

        #expect(proxy.reportedRemoteChangesStalled.isEmpty)
    }
}
