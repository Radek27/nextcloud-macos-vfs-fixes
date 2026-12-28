//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// Remembers, for each folder of one domain, the ETag it had when a working-set scan last checked everything the
/// working set holds below it, so a later scan can skip that folder while its ETag is the same.
///
/// The server gives a folder a new ETag whenever something below it changes, so an unchanged ETag means nothing
/// below it changed since. The ETag stored in the database is not enough for this: listing a folder stores the new
/// ETags of its subfolders without reading inside them.
///
/// Lock changes do not change ETags, so every ``fullScanInterval`` one scan reads everything without skipping. The
/// first scan without a record reads everything as well.
///
/// The record is kept in a file, because the system ends an idle extension often and a scan after a restart would
/// otherwise read everything again.
///
final class WorkingSetScanMemory: @unchecked Sendable {
    ///
    /// How often a scan reads all materialised folders without skipping unchanged ones.
    ///
    static let fullScanInterval: Duration = .seconds(60 * 60)

    private struct Stored: Codable {
        var verifiedEtags: [String: String]
        var lastFullScan: Date?
    }

    private let lock = NSLock()
    private var stored = Stored(verifiedEtags: [:], lastFullScan: nil)
    private var fileURL: URL?

    ///
    /// Keep the record in `url`, loading what an earlier process left there.
    ///
    func persist(to url: URL) {
        lock.lock()
        defer { lock.unlock() }
        fileURL = url

        if let data = try? Data(contentsOf: url), let loaded = try? JSONDecoder().decode(Stored.self, from: data) {
            stored = loaded
        }
    }

    ///
    /// Whether a scan starting at `now` may skip folders whose ETag is the remembered one; `false` when a scan that
    /// reads everything is due.
    ///
    func maySkipUnchangedFolders(at now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let lastFullScan = stored.lastFullScan else {
            return false
        }

        let interval = Double(Self.fullScanInterval.components.seconds)
        return now.timeIntervalSince(lastFullScan) >= 0 && now.timeIntervalSince(lastFullScan) < interval
    }

    ///
    /// The ETags at which the folders, by their `ocId`, were last checked with everything below them.
    ///
    var verifiedEtags: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return stored.verifiedEtags
    }

    ///
    /// Note the result of a finished scan.
    ///
    /// - Parameters:
    ///   - verified: The folders below which the scan read or skipped everything without an error, by their `ocId`,
    ///     with the ETag the server reported for them.
    ///   - forgotten: Folders whose record no longer holds, such as deleted ones.
    ///   - wasFullScan: Whether the scan read all materialised items without skipping any. This restarts
    ///     ``fullScanInterval`` even when some reads failed, so one unreadable folder does not make every scan read
    ///     everything.
    ///
    func recordCompletedScan(verified: [String: String], forgotten: Set<String>, wasFullScan: Bool, at now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }

        if wasFullScan {
            // Folders not visited by a full scan are no longer in the working set.
            stored.verifiedEtags = verified
            stored.lastFullScan = now
        } else {
            stored.verifiedEtags.merge(verified) { _, new in new }
        }

        for ocId in forgotten {
            stored.verifiedEtags[ocId] = nil
        }

        save()
    }

    ///
    /// Forget everything, so the next scan reads all materialised items.
    ///
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        stored = Stored(verifiedEtags: [:], lastFullScan: nil)
        save()
    }

    /// Call with `lock` held.
    private func save() {
        guard let fileURL, let data = try? JSONEncoder().encode(stored) else {
            return
        }

        try? data.write(to: fileURL, options: .atomic)
    }
}
