//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

///
/// Retries uploads the server refused with `423 Locked` as soon as the lock is gone.
///
/// A refused upload returns a transient error, so the system retries it on its own, but with a growing delay that
/// reaches an hour and more. This remembers the refused items and asks the system to run the modification again
/// when the lock is released: by our own `UNLOCK` (the document's Office lock file was deleted) or when an
/// enumeration reports the item without a lock.
///
/// The list lives in memory only. After the extension restarts, the system's own retries still apply.
///
public actor LockedUploadRetry {
    public typealias RetryRequest = @Sendable (_ identifier: NSFileProviderItemIdentifier, _ domain: NSFileProviderDomainIdentifier) async throws -> Void

    public static let shared = LockedUploadRetry()

    /// The shortest time between two retry requests for the same item, so that a server that still refuses the
    /// upload while reporting no lock does not cause a retry on every enumeration.
    static let minimumInterval: TimeInterval = 120

    private var refusedItems: [String: Date?] = [:]
    private let requestRetry: RetryRequest
    private let now: @Sendable () -> Date

    public init(
        now: @escaping @Sendable () -> Date = { Date() },
        requestRetry: @escaping RetryRequest = { identifier, domainIdentifier in
            // The manager is looked up by the domain identifier only.
            let domain = NSFileProviderDomain(identifier: domainIdentifier, displayName: "")
            guard let manager = NSFileProviderManager(for: domain) else {
                return
            }
            try await manager.requestModification(of: [.contents], forItemWithIdentifier: identifier)
        }
    ) {
        self.now = now
        self.requestRetry = requestRetry
    }

    /// The server refused to upload the item because it is locked.
    public func uploadWasRefused(ocId: String) {
        if refusedItems[ocId] == nil {
            refusedItems[ocId] = .some(nil)
        }
    }

    /// The item was uploaded, so nothing is waiting for its lock any more.
    public func uploadSucceeded(ocId: String) {
        refusedItems[ocId] = nil
    }

    ///
    /// The item is no longer locked on the server. Asks the system to upload it again if an upload was refused.
    ///
    /// - Returns: `true` if a retry was requested.
    ///
    @discardableResult
    public func lockWasReleased(ocId: String, domain: NSFileProviderDomainIdentifier?, log: any FileProviderLogging) async -> Bool {
        guard let domain, let entry = refusedItems[ocId] else {
            return false
        }

        let currentDate = now()
        if let lastRequest = entry, currentDate.timeIntervalSince(lastRequest) < Self.minimumInterval {
            return false
        }

        refusedItems[ocId] = .some(currentDate)
        let logger = FileProviderLogger(category: "LockedUploadRetry", log: log)

        do {
            try await requestRetry(NSFileProviderItemIdentifier(ocId), domain)
            logger.info("Lock released, requested a new upload of the item.", [.item: ocId])
            return true
        } catch {
            logger.error("Could not request a new upload after the lock was released.", [.item: ocId, .error: error])
            return false
        }
    }
}
