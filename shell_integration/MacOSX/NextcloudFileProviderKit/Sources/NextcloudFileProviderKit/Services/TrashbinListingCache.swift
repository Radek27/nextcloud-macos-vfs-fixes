//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudKit

///
/// Shares one listing of the server trash between permanent deletions that run close together.
///
/// Every permanent deletion from the trash looks up the item's current server name first, because the server can rename a trashed item after a name
/// collision. Listing the whole trash for each item made emptying a large trash take about two seconds per item. Deletions within ``maximumAge`` of
/// each other now share one listing, and concurrent deletions wait for the same request instead of starting their own.
///
/// A listing only ever confirms that an item is there. An item missing from a shared listing is looked up again in a fresh one before it counts as gone.
///
actor TrashbinListingCache {
    static let shared = TrashbinListingCache()

    static let maximumAge: TimeInterval = 30

    struct Listing: Sendable {
        let items: [NKTrash]
        let isFresh: Bool
    }

    private struct Key: Hashable {
        let remoteInterface: ObjectIdentifier
        let account: String
    }

    private struct Entry {
        let items: [NKTrash]
        let fetchedAt: Date
        /// An identifier can be reused for a new object after the old one is gone, so the entry checks it still belongs to the same one.
        weak var owner: AnyObject?

        func belongs(to remoteInterface: any RemoteInterface) -> Bool {
            owner != nil && owner === (remoteInterface as AnyObject)
        }
    }

    private var entries = [Key: Entry]()
    private var inFlight = [Key: Task<[NKTrash]?, Never>]()

    ///
    /// The trash listing of `account`, shared when a recent one exists unless `fresh` is set.
    ///
    /// - Returns: `nil` when the listing failed.
    ///
    func listing(
        account: String,
        remoteInterface: any RemoteInterface,
        fresh: Bool = false,
        now: Date = Date(),
        fetch: @Sendable @escaping () async -> [NKTrash]?
    ) async -> Listing? {
        let key = Key(remoteInterface: ObjectIdentifier(remoteInterface as AnyObject), account: account)

        if !fresh, let entry = entries[key], entry.belongs(to: remoteInterface), now.timeIntervalSince(entry.fetchedAt) < Self.maximumAge {
            return Listing(items: entry.items, isFresh: false)
        }

        // Deletions arriving together share the request that is already running.
        let task: Task<[NKTrash]?, Never>
        if let running = inFlight[key] {
            task = running
        } else {
            task = Task { await fetch() }
            inFlight[key] = task
        }

        let items = await task.value

        if inFlight[key] == task {
            inFlight[key] = nil
            if let items {
                entries[key] = Entry(items: items, fetchedAt: Date(), owner: remoteInterface as AnyObject)
            } else {
                entries[key] = nil
            }
        }

        return items.map { Listing(items: $0, isFresh: true) }
    }

    /// Forgets every cached and running listing. Meant for tests.
    func reset() {
        entries.removeAll()
        inFlight.removeAll()
    }

    /// Forget a permanently deleted item so later deletions do not resolve it from the shared listing.
    func remove(ocId: String, fileId: String, account: String, remoteInterface: any RemoteInterface) {
        let key = Key(remoteInterface: ObjectIdentifier(remoteInterface as AnyObject), account: account)

        guard let entry = entries[key], entry.belongs(to: remoteInterface) else {
            return
        }

        entries[key] = Entry(items: entry.items.filter { !TrashEntryMatching.isSame(remoteOcId: $0.ocId, remoteFileId: $0.fileId, localOcId: ocId, localFileId: fileId) }, fetchedAt: entry.fetchedAt, owner: entry.owner)
    }
}
