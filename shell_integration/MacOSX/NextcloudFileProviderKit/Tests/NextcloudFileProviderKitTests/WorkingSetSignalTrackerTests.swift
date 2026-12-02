//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@testable import NextcloudFileProviderKit
import Testing

///
/// Coverage for remembering change notifications that arrive while the working set is being scanned.
///
@Suite("Working-set signals during a scan")
struct WorkingSetSignalTrackerTests {
    @Test("No notification during the scan needs no further signal")
    func noSignalDuringScan() {
        let tracker = WorkingSetSignalTracker()
        tracker.scanStarted()
        #expect(tracker.isScanInProgress)
        #expect(tracker.scanFinished() == false)
        #expect(tracker.isScanInProgress == false)
    }

    @Test("A notification during the scan needs exactly one further signal")
    func signalDuringScan() {
        let tracker = WorkingSetSignalTracker()
        tracker.scanStarted()
        tracker.recordSignal()
        #expect(tracker.scanFinished())
        #expect(tracker.scanFinished() == false)
    }

    @Test("Several notifications during one scan are combined into one further signal")
    func severalSignalsAreCombined() {
        let tracker = WorkingSetSignalTracker()
        tracker.scanStarted()
        tracker.recordSignal()
        tracker.recordSignal()
        tracker.recordSignal()
        #expect(tracker.scanFinished())
        #expect(tracker.scanFinished() == false)
    }

    @Test("A notification before the scan is answered by the scan itself")
    func signalBeforeScan() {
        let tracker = WorkingSetSignalTracker()
        tracker.recordSignal()
        tracker.scanStarted()
        #expect(tracker.scanFinished() == false)
    }

    @Test("Without a marked scan nothing is reported")
    func finishWithoutStart() {
        let tracker = WorkingSetSignalTracker()
        tracker.recordSignal()
        #expect(tracker.isScanInProgress == false)
        #expect(tracker.scanFinished() == false)
    }

    @Test("A restarted scan only counts notifications after the restart")
    func restartedScan() {
        let tracker = WorkingSetSignalTracker()
        tracker.scanStarted()
        tracker.recordSignal()
        tracker.scanStarted()
        #expect(tracker.scanFinished() == false)

        tracker.scanStarted()
        tracker.recordSignal()
        tracker.scanStarted()
        tracker.recordSignal()
        #expect(tracker.scanFinished())
    }
}
