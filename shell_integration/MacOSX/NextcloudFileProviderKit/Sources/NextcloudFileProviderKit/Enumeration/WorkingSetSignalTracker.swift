//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// Remembers whether a change notification for one domain arrived while its working set was being scanned.
///
/// The system does not start another change enumeration for a working-set signal that arrives while one is already
/// running, so such a signal is lost and the change it announced stays invisible until an unrelated signal arrives.
/// The working-set enumeration asks this tracker after delivering its final batch and signals once more when needed.
///
final class WorkingSetSignalTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var signalCount = 0
    private var signalCountAtScanStart: Int?

    ///
    /// Whether a scan has been marked by ``scanStarted()`` and its changes are not delivered yet.
    ///
    var isScanInProgress: Bool {
        lock.lock()
        defer { lock.unlock() }
        return signalCountAtScanStart != nil
    }

    ///
    /// Note that a change notification signalled the working set.
    ///
    func recordSignal() {
        lock.lock()
        defer { lock.unlock() }
        signalCount += 1
    }

    ///
    /// Note that the working set is being scanned for changes. Calling it again, for a scan the system restarted,
    /// replaces the earlier mark.
    ///
    func scanStarted() {
        lock.lock()
        defer { lock.unlock() }
        signalCountAtScanStart = signalCount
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
}
