//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

extension Bundle {
    ///
    /// Revision of how ``Item`` properties such as `userInfo` are derived from the database.
    ///
    /// Increase it whenever a change adds or alters such a property, for example a new `userInfo` key that a context
    /// menu action depends on. Builds that keep the same `CFBundleShortVersionString` (every local build of a fork)
    /// would otherwise never refresh the system's cached item snapshots, and the new property would stay missing on all
    /// items the system already knows.
    ///
    /// - 1: `displayServerCopy` and `displayPasteOnServer` ("… on Server" actions).
    /// - 2: `displayPasteOnServer` also on files (pastes into their folder).
    ///
    static let itemDerivationRevision = 2

    ///
    /// The version that cached item snapshots are compared against: `CFBundleShortVersionString` plus
    /// ``itemDerivationRevision``. `nil` when the bundle has no version, e.g. in unit-test hosts.
    ///
    var itemSnapshotVersion: String? {
        guard let shortVersion = object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !shortVersion.isEmpty else {
            return nil
        }

        return "\(shortVersion)+r\(Self.itemDerivationRevision)"
    }
}
