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
    func recordSignal() {
        lock.lock()
        defer { lock.unlock() }
        signalCount += 1
        everythingRequested = true
    }

    ///
    /// Note that a change notification signalled the working set for changes in the given folders.
    ///
    /// - Parameter folders: The `ocId` of each materialised folder the notification named.
    ///
    func recordSignal(folders: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        signalCount += 1
        requestedFolders.formUnion(folders)
    }

    ///
    /// Note that the working set is being scanned for changes. Calling it again, for a scan the system restarted,
    /// replaces the earlier mark.
    ///
    /// - Returns: The folders named by the notifications since the last scan, or ``ScanScope/everything`` when a
    ///   notification did not name its folders or the system enumerates on its own.
    ///
    @discardableResult
    func scanStarted() -> ScanScope {
        lock.lock()
        defer { lock.unlock() }
        signalCountAtScanStart = signalCount
        scansStarted += 1

        let scope: ScanScope = everythingRequested || requestedFolders.isEmpty ? .everything : .folders(requestedFolders)
        everythingRequested = false
        requestedFolders = []
        return scope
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
