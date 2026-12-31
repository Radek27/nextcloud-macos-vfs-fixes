//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// The moves and renames of one domain which are being sent to the server. The server completes a move before the
/// database records it, so until then an item can be missing at the location the database still has for it.
///
final class ItemMoveActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var sourcePaths = [UUID: String]()

    ///
    /// Note that the item at `sourcePath` is about to be moved on the server.
    ///
    /// - Returns: The token to pass to ``finish(_:)`` once the database has the new location or the move failed.
    ///
    func begin(sourcePath: String) -> UUID {
        lock.lock()
        defer { lock.unlock() }
        let token = UUID()
        sourcePaths[token] = sourcePath
        return token
    }

    func finish(_ token: UUID) {
        lock.lock()
        defer { lock.unlock() }
        sourcePaths[token] = nil
    }

    ///
    /// The remote paths the items being moved now are moved away from.
    ///
    var runningSourcePaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(sourcePaths.values)
    }
}
