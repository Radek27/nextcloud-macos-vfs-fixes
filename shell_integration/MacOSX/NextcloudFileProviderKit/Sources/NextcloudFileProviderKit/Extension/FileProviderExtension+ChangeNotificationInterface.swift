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

    private func signalWorkingSet() {
        guard let fpManager = NSFileProviderManager(for: domain) else {
            logger.error("Could not get file provider manager for domain \(domain.displayName), cannot notify changes")
            return
        }

        fpManager.signalEnumerator(for: .workingSet) { error in
            if error != nil {
                self.logger.error("Error signalling enumerator for working set, received error: \(error!.localizedDescription)")
            }
        }
    }
}
