//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// How many item requests of one domain (creating, changing, deleting or downloading an item) are running, so a
/// working-set scan can leave them room on the connection and in the database.
///
final class ItemJobActivity: @unchecked Sendable {
    ///
    /// How many working-set scan reads may be in flight at once while no item request runs.
    ///
    static let idleScanConcurrency = 6

    ///
    /// How many working-set scan reads may be in flight at once while item requests run.
    ///
    static let busyScanConcurrency = 2

    private let lock = NSLock()
    private var count = 0

    ///
    /// Set the number of running item requests.
    ///
    func setRunningJobCount(_ newCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        count = newCount
    }

    ///
    /// How many working-set scan reads may be in flight now.
    ///
    var scanConcurrency: Int {
        lock.lock()
        defer { lock.unlock() }
        return count > 0 ? Self.busyScanConcurrency : Self.idleScanConcurrency
    }
}
