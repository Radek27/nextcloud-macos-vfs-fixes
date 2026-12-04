//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider

extension FileProviderExtension: ChangeNotificationInterface {
    public func notifyChange() {
        dbManager?.workingSetSignals.recordSignal()
        signalWorkingSet()
        reportRemoteChangesStalled()
    }

    ///
    /// Signal the working set for changes which a notification located in the given visited folders, so the next
    /// working-set scan only needs to read those.
    ///
    /// - Parameter folders: The `ocId` of each visited folder the notification named.
    ///
    func notifyChange(inFolders folders: Set<String>) {
        dbManager?.workingSetSignals.recordSignal(folders: folders)
        signalWorkingSet()
        reportRemoteChangesStalled()
    }

    ///
    /// Signal the working set for changes a push notification from the server located in the given visited folders.
    ///
    /// Unlike ``notifyChange(inFolders:)`` this holds back folders a targeted scan read only shortly before (see
    /// ``WorkingSetSignalTracker/pushedFolderScanCooldown``), so a server that changes folders whenever they are read
    /// cannot drive an endless scan loop.
    ///
    /// - Parameter folders: The `ocId` of each visited folder the notification named.
    ///
    func notifyPushedChange(inFolders folders: Set<String>) {
        guard let tracker = dbManager?.workingSetSignals else {
            notifyChange()
            return
        }

        let decision = tracker.recordPushSignal(folders: folders)

        if decision.signalNow {
            signalWorkingSet()
        }

        if let delay = decision.releaseHeldBackAfter {
            logger.info("Folders named by a push were scanned shortly before; checking them again in \(delay.components.seconds) s.", [.item: folders.sorted().joined(separator: ",")])

            Task { [weak self] in
                try? await Task.sleep(for: delay)

                guard let self, tracker.releaseHeldBackFolders() else {
                    return
                }

                logger.info("Signalling the working set for folders held back after a push.")
                signalWorkingSet()
            }
        }

        reportRemoteChangesStalled()
    }

    ///
    /// Tell the app whether the system has stopped answering working-set signals, so it can warn that server changes no
    /// longer arrive. Nothing is reported while synchronization is blocked, because then the refusal is intended.
    ///
    func reportRemoteChangesStalled() {
        guard let dbManager, !blockSync else {
            return
        }

        let stalled = dbManager.workingSetSignals.isSignalOverdue()

        if stalled {
            logger.error("The system has not asked for working-set changes since an earlier signal; server changes do not arrive.", [.domain: domain.identifier.rawValue])
        }

        app?.reportRemoteChangesStalled?(stalled, forDomainIdentifier: domain.identifier.rawValue)
    }

    ///
    /// How long to wait for the system to start a scan after a signal before signalling once more.
    ///
    static let signalFollowUpDelay: Duration = .seconds(5)

    ///
    /// Signal the working set. When no scan is running, check after ``signalFollowUpDelay`` whether the system started
    /// one, and signal once more if not: it sometimes drops a signal that arrives just after a scan ended. While a scan
    /// runs, the enumerator signals again after it instead.
    ///
    private func signalWorkingSet(followingUp: Bool = true) {
        guard let fpManager = NSFileProviderManager(for: domain) else {
            logger.error("Could not get file provider manager for domain \(domain.displayName), cannot notify changes")
            return
        }

        fpManager.signalEnumerator(for: .workingSet) { error in
            if error != nil {
                self.logger.error("Error signalling enumerator for working set, received error: \(error!.localizedDescription)")
            }
        }

        guard followingUp, let tracker = dbManager?.workingSetSignals, !tracker.isScanInProgress else {
            return
        }

        let scanCount = tracker.scanCount

        Task { [weak self] in
            try? await Task.sleep(for: Self.signalFollowUpDelay)

            guard let self, tracker.signalNeedsFollowUp(sentAtScanCount: scanCount) else {
                return
            }

            logger.info("The system did not start a working-set scan after a signal; signalling once more.")
            signalWorkingSet(followingUp: false)
        }
    }
}
