//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// Remembers whether a change notification for one domain arrived while its working set was being scanned, and
/// which folders the notifications since the last scan named.
///
/// The system does not start another change enumeration for a working-set signal that arrives while one is already
/// running, so such a signal is lost and the change it announced stays invisible until an unrelated signal arrives.
/// The working-set enumeration asks this tracker after delivering its final batch and signals once more when needed.
///
/// A scan of all materialised items reads every visited folder and can take many minutes in a large account. When
/// all notifications since the last scan named the folders they changed, only those folders need to be read.
///
/// It also tells when the system has stopped answering signals. After repeated errors the system can stop asking for
/// working-set changes for good, and nothing else reports that.
///
final class WorkingSetSignalTracker: @unchecked Sendable {
    ///
    /// What a working-set scan has to read.
    ///
    enum ScanScope: Equatable {
        /// All materialised items.
        case everything
        /// Only these folders, by their `ocId`.
        case folders(Set<String>)
    }

    private let lock = NSLock()
    private var signalCount = 0
    private var signalCountAtScanStart: Int?
    private var everythingRequested = false
    private var requestedFolders = Set<String>()
    private var scansStarted = 0
    private var oldestUnansweredSignal: SuspendingClock.Instant?
    private var lastScanStart: SuspendingClock.Instant?
    private var lastTargetedScan = [String: SuspendingClock.Instant]()
    private var heldBackFolders = Set<String>()
    private var heldBackReleaseScheduled = false
    private var currentScanFolders = Set<String>()

    ///
    /// What to do about a push notification that named folders, see ``recordPushSignal(folders:at:)``.
    ///
    struct PushSignalDecision: Equatable {
        /// Whether some of the folders must be scanned now, so the working set has to be signalled now.
        var signalNow: Bool
        /// When set, some folders were held back; call ``releaseHeldBackFolders(at:)`` after this delay and signal
        /// the working set if it returns `true`.
        var releaseHeldBackAfter: Duration?
    }

    ///
    /// How long a folder read by a targeted scan is not read again because of another push notification, unless
    /// that scan found changed files (see ``scanFoundFileChanges()``).
    ///
    /// Some servers change a folder's ETag whenever it is read, for example an external storage that checks for
    /// changes on every access and cannot scan an unreadable subfolder. The server then announces the change it made
    /// itself, the next targeted scan reads the folder again, and the loop runs every few seconds. Such a scan finds
    /// nothing but folders with a new ETag. Holding those folders back bounds the loop to one round per cooldown.
    /// Folders where a scan found changed files are not held back, so a series of uploads, such as photos from a phone,
    /// keeps appearing one by one.
    ///
    static let pushedFolderScanCooldown: Duration = .seconds(60)

    ///
    /// How long a signal may stay unanswered before the system is considered to have stopped asking for changes.
    /// The clock does not advance while the Mac sleeps.
    ///
    static let unansweredSignalLimit: Duration = .seconds(30 * 60)

    ///
    /// How long a scan may run before it no longer explains why later signals are unanswered. A scan of a large
    /// account can take many minutes, and the system does not start another one while it runs.
    ///
    static let scanDurationLimit: Duration = .seconds(2 * 60 * 60)

    ///
    /// How many scans have been marked by ``scanStarted()``, to tell whether the system started another scan by itself.
    ///
    var scanCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scansStarted
    }

    ///
    /// Whether a scan has been marked by ``scanStarted()`` and its changes are not delivered yet.
    ///
    var isScanInProgress: Bool {
        lock.lock()
        defer { lock.unlock() }
        return signalCountAtScanStart != nil
    }

    ///
    /// Note that a change notification signalled the working set without naming the folders it changed.
    ///
    func recordSignal(at now: SuspendingClock.Instant = .now) {
        lock.lock()
        defer { lock.unlock() }
        signalCount += 1
        everythingRequested = true
        oldestUnansweredSignal = oldestUnansweredSignal ?? now
    }

    ///
    /// Note that a change notification signalled the working set for changes in the given folders.
    ///
    /// - Parameter folders: The `ocId` of each materialised folder the notification named.
    ///
    func recordSignal(folders: Set<String>, at now: SuspendingClock.Instant = .now) {
        lock.lock()
        defer { lock.unlock() }
        signalCount += 1
        requestedFolders.formUnion(folders)
        oldestUnansweredSignal = oldestUnansweredSignal ?? now
    }

    ///
    /// Note that a push notification from the server named the given folders as changed.
    ///
    /// Folders that a targeted scan started reading less than ``pushedFolderScanCooldown`` ago are held back until
    /// the cooldown has passed; the others are requested for the next scan as in ``recordSignal(folders:at:)``.
    ///
    /// - Parameter folders: The `ocId` of each materialised folder the notification named.
    /// - Returns: Whether to signal now, and when to release held-back folders. No release delay is returned while
    ///   an earlier release is still scheduled; that release takes the newly held-back folders along.
    ///
    func recordPushSignal(folders: Set<String>, at now: SuspendingClock.Instant = .now) -> PushSignalDecision {
        lock.lock()
        defer { lock.unlock() }

        var dueFolders = Set<String>()
        var latestCooldownEnd: SuspendingClock.Instant?

        for folder in folders {
            if let lastScan = lastTargetedScan[folder], now < lastScan + Self.pushedFolderScanCooldown {
                let cooldownEnd = lastScan + Self.pushedFolderScanCooldown
                latestCooldownEnd = max(latestCooldownEnd ?? cooldownEnd, cooldownEnd)
                heldBackFolders.insert(folder)
            } else {
                dueFolders.insert(folder)
            }
        }

        if !dueFolders.isEmpty {
            signalCount += 1
            requestedFolders.formUnion(dueFolders)
        }

        if !folders.isEmpty {
            oldestUnansweredSignal = oldestUnansweredSignal ?? now
        }

        var releaseDelay: Duration?

        if let latestCooldownEnd, !heldBackReleaseScheduled {
            heldBackReleaseScheduled = true
            releaseDelay = now.duration(to: latestCooldownEnd)
        }

        return PushSignalDecision(signalNow: !dueFolders.isEmpty, releaseHeldBackAfter: releaseDelay)
    }

    ///
    /// Request the folders held back by ``recordPushSignal(folders:at:)`` for the next scan.
    ///
    /// - Returns: `true` when folders were released, so the working set must be signalled.
    ///
    func releaseHeldBackFolders(at now: SuspendingClock.Instant = .now) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        heldBackReleaseScheduled = false

        guard !heldBackFolders.isEmpty else {
            return false
        }

        signalCount += 1
        requestedFolders.formUnion(heldBackFolders)
        heldBackFolders = []
        oldestUnansweredSignal = oldestUnansweredSignal ?? now
        return true
    }

    ///
    /// Note that the working set is being scanned for changes. Calling it again, for a scan the system restarted,
    /// replaces the earlier mark.
    ///
    /// - Returns: The folders named by the notifications since the last scan, or ``ScanScope/everything`` when a
    ///   notification did not name its folders or the system enumerates on its own.
    ///
    @discardableResult
    func scanStarted(at now: SuspendingClock.Instant = .now) -> ScanScope {
        lock.lock()
        defer { lock.unlock() }
        signalCountAtScanStart = signalCount
        scansStarted += 1
        oldestUnansweredSignal = nil
        lastScanStart = now

        let scope: ScanScope = everythingRequested || requestedFolders.isEmpty ? .everything : .folders(requestedFolders)

        lastTargetedScan = lastTargetedScan.filter { now < $0.value + Self.pushedFolderScanCooldown }

        if case let .folders(folders) = scope {
            for folder in folders {
                lastTargetedScan[folder] = now
            }
            currentScanFolders = folders
        } else {
            currentScanFolders = []
        }

        everythingRequested = false
        requestedFolders = []
        return scope
    }

    ///
    /// Note that the scan marked by ``scanStarted(at:)`` found changed, new or deleted files, or deleted folders, so
    /// the pushes about its folders were real changes and not the server announcing that it was read.
    ///
    /// Ends the cooldown of the scan's folders and requests those of them held back meanwhile for the next scan; the
    /// working set then has to be signalled again after the scan, as ``scanFinished()`` reports.
    ///
    func scanFoundFileChanges() {
        lock.lock()
        defer { lock.unlock() }

        for folder in currentScanFolders {
            lastTargetedScan[folder] = nil
        }

        let released = heldBackFolders.intersection(currentScanFolders)

        guard !released.isEmpty else {
            return
        }

        heldBackFolders.subtract(released)
        requestedFolders.formUnion(released)
        signalCount += 1
    }

    ///
    /// Whether a working-set signal sent when ``scanCount`` was `scanCount` has gone unanswered and should be sent once
    /// more: no scan has started since, none is running, and a request is still waiting for a scan.
    ///
    /// The system sometimes drops a signal that arrives just after it delivered the last batch of a scan. Signals that
    /// arrive while a scan runs are handled by ``scanFinished()`` instead.
    ///
    func signalNeedsFollowUp(sentAtScanCount scanCount: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        return scansStarted == scanCount
            && signalCountAtScanStart == nil
            && (everythingRequested || !requestedFolders.isEmpty)
    }

    ///
    /// Note that the changes of the scan have been delivered.
    ///
    /// - Returns: `true` when a change notification arrived since ``scanStarted()``, so the working set must be
    ///   signalled again; `false` otherwise, including when no scan was marked.
    ///
    func scanFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let signalCountAtScanStart else {
            return false
        }

        self.signalCountAtScanStart = nil
        return signalCount != signalCountAtScanStart
    }

    ///
    /// Whether the system has left a signal unanswered for too long, which means it has most likely stopped asking for
    /// working-set changes and no server change reaches the local files.
    ///
    /// A running scan answers the signals that arrive meanwhile, unless it has been running for longer than
    /// ``scanDurationLimit``.
    ///
    func isSignalOverdue(at now: SuspendingClock.Instant = .now) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let oldestUnansweredSignal, oldestUnansweredSignal.duration(to: now) >= Self.unansweredSignalLimit else {
            return false
        }

        if signalCountAtScanStart != nil, let lastScanStart, lastScanStart.duration(to: now) < Self.scanDurationLimit {
            return false
        }

        return true
    }
}
