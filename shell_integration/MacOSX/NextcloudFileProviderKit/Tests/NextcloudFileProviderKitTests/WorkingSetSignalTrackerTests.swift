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

    @Test("A scan the system starts on its own reads everything")
    func scopeWithoutNotification() {
        let tracker = WorkingSetSignalTracker()
        #expect(tracker.scanStarted() == .everything)
    }

    @Test("Notifications naming their folders limit the scan to those folders")
    func scopeOfNamedFolders() {
        let tracker = WorkingSetSignalTracker()
        tracker.recordSignal(folders: ["a"])
        tracker.recordSignal(folders: ["b", "c"])
        #expect(tracker.scanStarted() == .folders(["a", "b", "c"]))
    }

    @Test("One notification without folders makes the scan read everything")
    func scopeWithUnnamedNotification() {
        let tracker = WorkingSetSignalTracker()
        tracker.recordSignal(folders: ["a"])
        tracker.recordSignal()
        #expect(tracker.scanStarted() == .everything)
    }

    @Test("The named folders are handed to one scan only")
    func scopeIsConsumed() {
        let tracker = WorkingSetSignalTracker()
        tracker.recordSignal(folders: ["a"])
        #expect(tracker.scanStarted() == .folders(["a"]))
        _ = tracker.scanFinished()
        #expect(tracker.scanStarted() == .everything)
    }

    @Test("Folders named during a scan are kept for the next scan and need a further signal")
    func foldersNamedDuringScan() {
        let tracker = WorkingSetSignalTracker()
        tracker.recordSignal()
        #expect(tracker.scanStarted() == .everything)
        tracker.recordSignal(folders: ["a"])
        #expect(tracker.scanFinished())
        #expect(tracker.scanStarted() == .folders(["a"]))
    }

    @Test("Every marked scan is counted, so a scan the system started by itself can be told apart")
    func scanCount() {
        let tracker = WorkingSetSignalTracker()
        let before = tracker.scanCount
        tracker.scanStarted()
        _ = tracker.scanFinished()
        #expect(tracker.scanCount == before + 1)
        tracker.scanStarted()
        #expect(tracker.scanCount == before + 2)
    }

    @Test("Without any signal nothing is overdue")
    func noSignalIsNotOverdue() {
        let tracker = WorkingSetSignalTracker()
        #expect(tracker.isSignalOverdue() == false)
    }

    @Test("A signal becomes overdue only after the limit")
    func signalBecomesOverdue() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        tracker.recordSignal(at: start)
        #expect(tracker.isSignalOverdue(at: start + .seconds(29 * 60)) == false)
        #expect(tracker.isSignalOverdue(at: start + WorkingSetSignalTracker.unansweredSignalLimit))
    }

    @Test("Later signals do not restart the waiting time")
    func laterSignalsKeepTheOldest() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        tracker.recordSignal(folders: ["folder"], at: start)
        tracker.recordSignal(at: start + .seconds(25 * 60))
        #expect(tracker.isSignalOverdue(at: start + .seconds(31 * 60)))
    }

    @Test("A scan answers the signals before it")
    func scanAnswersSignals() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        tracker.recordSignal(at: start)
        tracker.scanStarted(at: start + .seconds(60))
        _ = tracker.scanFinished()
        #expect(tracker.isSignalOverdue(at: start + .seconds(3 * 60 * 60)) == false)
    }

    @Test("A signal after a finished scan can become overdue")
    func signalAfterScanBecomesOverdue() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        tracker.scanStarted(at: start)
        _ = tracker.scanFinished()
        tracker.recordSignal(at: start + .seconds(60))
        #expect(tracker.isSignalOverdue(at: start + .seconds(31 * 60)))
    }

    @Test("A long but running scan explains unanswered signals until its own limit")
    func runningScanExplainsUnansweredSignals() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        tracker.scanStarted(at: start)
        tracker.recordSignal(at: start + .seconds(60))
        #expect(tracker.isSignalOverdue(at: start + .seconds(60 * 60)) == false)
        #expect(tracker.isSignalOverdue(at: start + WorkingSetSignalTracker.scanDurationLimit))
    }
}
