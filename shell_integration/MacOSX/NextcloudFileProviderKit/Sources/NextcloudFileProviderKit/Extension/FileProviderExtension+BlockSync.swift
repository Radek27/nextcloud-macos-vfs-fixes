//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation

public extension FileProviderExtension {
    ///
    /// Whether synchronization with the server is currently blocked, either by the process-global `blockSync` default or because the user paused this
    /// domain in the app (``FileProviderDomainDefaults/syncPaused``).
    ///
    /// A key which is absent, or set to something which is not a boolean, means synchronization is not blocked. A malformed value must never be a reason to stop synchronizing.
    ///
    var blockSync: Bool {
        config.blockSync ?? false || config.syncPaused
    }

    ///
    /// Pause or resume synchronization of this domain. See `ClientCommunicationProtocol.setSyncPaused(_:)`.
    ///
    internal func applySyncPaused(_ paused: Bool) {
        guard config.syncPaused != paused else {
            reportCurrentSyncState()
            return
        }

        config.syncPaused = paused

        if paused {
            // Refusing new requests is not enough: a large upload would keep going for minutes.
            let cancelled = transfers.cancelAll()
            logger.info("Paused synchronization.", [.name: "\(cancelled) transfers cancelled"])
        } else {
            logger.info("Resumed synchronization, releasing throttled items.")
            releaseThrottledItems()
        }

        reportCurrentSyncState()
    }

    ///
    /// Let the system ask again for what was refused with `serverUnreachable` while synchronization was blocked or paused.
    ///
    internal func releaseThrottledItems() {
        manager?.signalErrorResolved(NSFileProviderError(.serverUnreachable)) { [weak self] error in
            guard let error else {
                return
            }

            self?.logger.error("Could not report that synchronization is no longer blocked.", [.error: error])
        }
    }

    ///
    /// The error to complete a transfer with that ``TransferReporter`` cancelled: while paused the system retries it after resuming; otherwise the user
    /// cancelled it.
    ///
    internal func cancelledTransferError() -> Error {
        blockSync ? NSFileProviderError(.serverUnreachable) : NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
    }

    ///
    /// Watch for synchronization being unblocked, and let the system retry what it held back.
    ///
    /// The gates deliberately do not depend on this observation. It exists so that recovery is prompt rather than waiting for whatever the system would have done next: items the framework throttled because of the errors returned while blocked are released with `signalErrorResolved(_:completionHandler:)`, so that the work refused while blocked is asked for again. Should the notification ever be missed, the only consequence is that recovery waits for the next natural signal, and the client can never be left blocked.
    ///
    /// The working set is deliberately **not** signalled here. Doing so enumerates the server before the released uploads are retried, and an item which changed on both sides then has its base version refreshed by that enumeration — so the upload which follows no longer looks like a conflict and quietly overwrites the newer version on the server. Remote changes are found soon enough anyway, because the app is still polling or listening and signals the working set itself. Releasing the throttle is this observation's whole job.
    ///
    internal func observeBlockSync() {
        blockSyncObservation = UserDefaults.standard.observe(\.blockSync, options: [.new]) { [weak self] _, _ in
            guard let self, blockSync == false else {
                return
            }

            logger.info("Synchronization is no longer blocked, releasing throttled items.")
            releaseThrottledItems()
        }
    }
}
