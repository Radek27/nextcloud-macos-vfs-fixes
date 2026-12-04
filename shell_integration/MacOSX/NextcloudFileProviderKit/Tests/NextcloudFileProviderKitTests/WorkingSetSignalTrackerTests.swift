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

    // MARK: - Cooldown for folders named by push notifications

    @Test("A push for folders not scanned recently is answered at once")
    func pushForColdFoldersSignalsNow() {
        let tracker = WorkingSetSignalTracker()
        let decision = tracker.recordPushSignal(folders: ["a", "b"])
        #expect(decision == .init(signalNow: true, releaseHeldBackAfter: nil))
        #expect(tracker.scanStarted() == .folders(["a", "b"]))
    }

    @Test("A server that changes a folder whenever it is read cannot loop faster than the cooldown")
    func pushEchoAfterTargetedScanIsHeldBack() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        _ = tracker.recordPushSignal(folders: ["a"], at: start)
        #expect(tracker.scanStarted(at: start) == .folders(["a"]))

        // The server announces the ETag change it made because of that read, during the scan.
        let echo = tracker.recordPushSignal(folders: ["a"], at: start + .seconds(2))
        #expect(echo == .init(signalNow: false, releaseHeldBackAfter: WorkingSetSignalTracker.pushedFolderScanCooldown - .seconds(2)))
        // No immediate re-signal after the scan for the held-back folder.
        #expect(tracker.scanFinished() == false)

        // A further echo while the release is pending does not schedule another one.
        let secondEcho = tracker.recordPushSignal(folders: ["a"], at: start + .seconds(10))
        #expect(secondEcho == .init(signalNow: false, releaseHeldBackAfter: nil))

        // After the cooldown the folder is requested once.
        #expect(tracker.releaseHeldBackFolders(at: start + .seconds(60)))
        #expect(tracker.scanStarted(at: start + .seconds(61)) == .folders(["a"]))
        #expect(tracker.releaseHeldBackFolders(at: start + .seconds(62)) == false)
    }

    @Test("Folders not scanned recently are not delayed by held-back ones in the same push")
    func pushMixingHeldBackAndDueFolders() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        _ = tracker.recordPushSignal(folders: ["root"], at: start)
        _ = tracker.scanStarted(at: start)
        _ = tracker.scanFinished()

        // A new photo in "photos": the push names it and the root, which was just scanned.
        let decision = tracker.recordPushSignal(folders: ["root", "photos"], at: start + .seconds(5))
        #expect(decision.signalNow)
        #expect(decision.releaseHeldBackAfter == .seconds(55))
        #expect(tracker.scanStarted(at: start + .seconds(6)) == .folders(["photos"]))
        _ = tracker.scanFinished()

        #expect(tracker.releaseHeldBackFolders(at: start + .seconds(60)))
        #expect(tracker.scanStarted(at: start + .seconds(61)) == .folders(["root"]))
    }

    @Test("A held-back push still counts as an unanswered signal")
    func heldBackPushCanBecomeOverdue() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        _ = tracker.recordPushSignal(folders: ["a"], at: start)
        _ = tracker.scanStarted(at: start)
        _ = tracker.scanFinished()
        _ = tracker.recordPushSignal(folders: ["a"], at: start + .seconds(1))
        #expect(tracker.isSignalOverdue(at: start + .seconds(1) + WorkingSetSignalTracker.unansweredSignalLimit))
    }

    @Test("A scan of everything does not start the cooldown")
    func fullScanDoesNotHoldBackFolders() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        #expect(tracker.scanStarted(at: start) == .everything)
        _ = tracker.scanFinished()
        #expect(tracker.recordPushSignal(folders: ["a"], at: start + .seconds(1)).signalNow)
    }

    @Test("Signals that are not pushes are never held back")
    func nonPushSignalIgnoresCooldown() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        _ = tracker.recordPushSignal(folders: ["a"], at: start)
        _ = tracker.scanStarted(at: start)
        _ = tracker.scanFinished()
        tracker.recordSignal(folders: ["a"], at: start + .seconds(1))
        #expect(tracker.scanStarted(at: start + .seconds(2)) == .folders(["a"]))
    }

    @Test("The cooldown ends after the configured time")
    func cooldownEnds() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        _ = tracker.recordPushSignal(folders: ["a"], at: start)
        _ = tracker.scanStarted(at: start)
        _ = tracker.scanFinished()
        let later = tracker.recordPushSignal(folders: ["a"], at: start + WorkingSetSignalTracker.pushedFolderScanCooldown)
        #expect(later == .init(signalNow: true, releaseHeldBackAfter: nil))
    }

    @Test("A scan that found changed files ends its folders' cooldown and releases what was held back")
    func fileChangesEndTheCooldown() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        _ = tracker.recordPushSignal(folders: ["photos", "other"], at: start)
        #expect(tracker.scanStarted(at: start) == .folders(["photos", "other"]))

        // Second photo pushed during the scan of the first, plus a folder from an earlier scan that stays held back.
        _ = tracker.recordPushSignal(folders: ["photos"], at: start + .seconds(1))
        tracker.scanFoundFileChanges()
        #expect(tracker.scanFinished(), "the released folder needs another signal")
        #expect(tracker.scanStarted(at: start + .seconds(7)) == .folders(["photos"]))
        _ = tracker.scanFinished()

        // The scan at +7 s starts a new cooldown for "photos" only if it again finds no file changes.
        #expect(tracker.recordPushSignal(folders: ["other"], at: start + .seconds(8)).signalNow)
    }

    @Test("A scan of everything that found changed files releases nothing")
    func fileChangesInFullScanReleaseNothing() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        _ = tracker.recordPushSignal(folders: ["a"], at: start)
        _ = tracker.scanStarted(at: start)
        _ = tracker.scanFinished()
        _ = tracker.recordPushSignal(folders: ["a"], at: start + .seconds(1))

        tracker.recordSignal(at: start + .seconds(2))
        #expect(tracker.scanStarted(at: start + .seconds(3)) == .everything)
        tracker.scanFoundFileChanges()
        #expect(tracker.scanFinished() == false)
        #expect(tracker.releaseHeldBackFolders(at: start + .seconds(60)))
    }

    // MARK: - Following up signals the system dropped

    @Test("A signal with no scan started since needs a follow-up")
    func unansweredSignalNeedsFollowUp() {
        let tracker = WorkingSetSignalTracker()
        _ = tracker.scanStarted()
        _ = tracker.scanFinished()
        let sentAt = tracker.scanCount
        _ = tracker.recordPushSignal(folders: ["photos"])
        #expect(tracker.signalNeedsFollowUp(sentAtScanCount: sentAt))
    }

    @Test("A signal answered by a scan needs no follow-up")
    func answeredSignalNeedsNoFollowUp() {
        let tracker = WorkingSetSignalTracker()
        let sentAt = tracker.scanCount
        tracker.recordSignal()
        _ = tracker.scanStarted()
        #expect(tracker.signalNeedsFollowUp(sentAtScanCount: sentAt) == false, "scan running")
        _ = tracker.scanFinished()
        #expect(tracker.signalNeedsFollowUp(sentAtScanCount: sentAt) == false, "scan done")
    }

    @Test("Nothing waiting for a scan needs no follow-up")
    func nothingPendingNeedsNoFollowUp() {
        let tracker = WorkingSetSignalTracker()
        let start = SuspendingClock.now
        _ = tracker.recordPushSignal(folders: ["a"], at: start)
        _ = tracker.scanStarted(at: start)
        _ = tracker.scanFinished()
        let sentAt = tracker.scanCount
        // Only a held-back folder: its release signals later by itself.
        _ = tracker.recordPushSignal(folders: ["a"], at: start + .seconds(1))
        #expect(tracker.signalNeedsFollowUp(sentAtScanCount: sentAt) == false)
    }
}
