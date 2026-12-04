//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import Testing

///
/// The version that decides whether the system's cached item snapshots are refreshed.
///
@Suite("Item snapshot version")
struct ItemSnapshotVersionTests {
    private func bundle(shortVersion: String?) throws -> (Bundle, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": "test.\(UUID().uuidString)"]
        info["CFBundleShortVersionString"] = shortVersion
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: directory.appendingPathComponent("Info.plist"))
        return (try #require(Bundle(url: directory)), directory)
    }

    /// Local fork builds keep the upstream version, so the revision is what makes them refresh changed item properties.
    @Test func carriesTheDerivationRevision() throws {
        let (bundle, directory) = try bundle(shortVersion: "35.0.5")
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(bundle.itemSnapshotVersion == "35.0.5+r\(Bundle.itemDerivationRevision)")
        #expect(bundle.itemSnapshotVersion != "35.0.5", "Must differ from the version stored by builds before the revision existed.")
    }

    @Test func isMissingWithoutABundleVersion() throws {
        let (bundle, directory) = try bundle(shortVersion: nil)
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(bundle.itemSnapshotVersion == nil)
    }
}
