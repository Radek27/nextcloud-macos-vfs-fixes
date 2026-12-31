//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

///
/// User defaults of a single test, stored in a temporary folder.
///
/// A suite with a plain name is stored in `~/Library/Preferences`, where an empty file stays behind even after `removePersistentDomain(forName:)`. A suite named by an absolute path is stored at that path instead, so it can be deleted.
///
struct TemporaryDefaults {
    let suiteName: String
    let defaults: UserDefaults
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TemporaryDefaults-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = directory.appendingPathComponent("defaults").path
        defaults = try #require(UserDefaults(suiteName: suiteName))
    }

    /// Call this in a `defer` block right after creating the defaults.
    func remove() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults.synchronize()
        try? FileManager.default.removeItem(at: directory)
    }
}
