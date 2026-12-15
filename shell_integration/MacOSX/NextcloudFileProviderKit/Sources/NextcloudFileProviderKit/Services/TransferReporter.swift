//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation

///
/// Keeps the files the extension is uploading or downloading right now, so the main app can show a row with progress for each of them.
///
/// The system's global progress only has totals. This list adds the names and the bytes moved per file. It only holds the files the system has handed to the
/// extension, not the ones still queued by the system.
///
/// Changes are sent at most once per ``interval``, the full list each time. When the last transfer ends, an empty list is sent.
///
final class TransferReporter: @unchecked Sendable {
    enum Direction: String, Codable {
        case upload
        case download
    }

    struct Entry: Equatable, Codable {
        let identifier: String
        let relativePath: String
        let fileName: String
        let direction: Direction
        var completedBytes: Int64
        var totalBytes: Int64
    }

    ///
    /// The most entries sent to the app. The system runs only a few transfers at once, so this is only a guard.
    ///
    static let maximumReportedEntries = 20

    ///
    /// The shortest time between two lists sent to the app.
    ///
    static let defaultInterval: TimeInterval = 0.5

    private let interval: TimeInterval
    private let send: @Sendable (_ json: String) -> Void
    private let queue = DispatchQueue(label: "com.nextcloud.fileprovider.transferreporter")

    private let lock = NSLock()
    private var entries = [UUID: Entry]()
    private var order = [UUID]()
    private var observations = [UUID: NSKeyValueObservation]()
    private var progresses = [UUID: Progress]()
    private var cancelledTokens = Set<UUID>()
    private var sendScheduled = false
    private var lastSentAt: DispatchTime?
    private var lastSentJson: String?

    ///
    /// - Parameters:
    ///   - interval: The shortest time between two lists sent to the app.
    ///   - send: Called on a private serial queue with the current list as JSON.
    ///
    init(interval: TimeInterval = TransferReporter.defaultInterval, send: @escaping @Sendable (_ json: String) -> Void) {
        self.interval = interval
        self.send = send
    }

    ///
    /// Start listing a transfer and follow `progress`, whose units are bytes. Returns the token to pass to ``end(_:)``.
    ///
    @discardableResult
    func begin(identifier: NSFileProviderItemIdentifier, relativePath: String, fileName: String, direction: Direction, expectedBytes: Int64, progress: Progress) -> UUID {
        let token = UUID()
        let entry = Entry(
            identifier: identifier.rawValue,
            relativePath: relativePath,
            fileName: fileName,
            direction: direction,
            completedBytes: 0,
            totalBytes: max(expectedBytes, 0)
        )

        lock.lock()
        entries[token] = entry
        order.append(token)
        progresses[token] = progress
        lock.unlock()

        let observation = progress.observe(\.completedUnitCount) { [weak self] progress, _ in
            self?.update(token, completed: progress.completedUnitCount, total: progress.totalUnitCount)
        }

        lock.lock()
        if entries[token] != nil {
            observations[token] = observation
        } else {
            observation.invalidate()
        }
        lock.unlock()

        update(token, completed: progress.completedUnitCount, total: progress.totalUnitCount)
        changed()
        return token
    }

    ///
    /// Stop listing a transfer, whether it succeeded or failed. Returns `true` when ``cancelAll()`` cancelled it.
    ///
    @discardableResult
    func end(_ token: UUID) -> Bool {
        lock.lock()
        let removed = entries.removeValue(forKey: token) != nil
        order.removeAll { $0 == token }
        let observation = observations.removeValue(forKey: token)
        progresses.removeValue(forKey: token)
        let wasCancelled = cancelledTokens.remove(token) != nil
        lock.unlock()

        observation?.invalidate()

        if removed {
            changed()
        }

        return wasCancelled
    }

    ///
    /// Cancel every running transfer, as when the user pauses synchronization. Returns how many were cancelled.
    ///
    @discardableResult
    func cancelAll() -> Int {
        lock.lock()
        let toCancel = order.compactMap { token in progresses[token] }
        cancelledTokens.formUnion(order)
        lock.unlock()

        // Outside the lock: the cancellation handlers can call back into this reporter.
        for progress in toCancel {
            progress.cancel()
        }

        return toCancel.count
    }

    ///
    /// Cancel the running transfers of items inside the folder at `relativePath` (relative to the domain root, as
    /// passed to ``begin(identifier:relativePath:fileName:direction:expectedBytes:progress:)``), e.g. when the folder
    /// goes to the trash. Returns how many were cancelled; ``end(_:)`` returns `true` for them.
    ///
    @discardableResult
    func cancel(under relativePath: String) -> Int {
        let prefix = relativePath.hasSuffix("/") ? relativePath : relativePath + "/"

        lock.lock()
        let tokens = order.filter { token in entries[token]?.relativePath.hasPrefix(prefix) == true }
        let toCancel = tokens.compactMap { token in progresses[token] }
        cancelledTokens.formUnion(tokens)
        lock.unlock()

        // Outside the lock: the cancellation handlers can call back into this reporter.
        for progress in toCancel {
            progress.cancel()
        }

        return toCancel.count
    }

    ///
    /// The current list as JSON, oldest first, capped at ``maximumReportedEntries``.
    ///
    func snapshot() -> String {
        lock.lock()
        let listed = order.prefix(Self.maximumReportedEntries).compactMap { entries[$0] }
        lock.unlock()

        guard let data = try? JSONEncoder().encode(listed), let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }

        return json
    }

    ///
    /// Send the current list now, also when it has not changed. Used when the app connects.
    ///
    func publishNow() {
        queue.async { [self] in
            flush(force: true)
        }
    }

    private func update(_ token: UUID, completed: Int64, total: Int64) {
        lock.lock()
        guard var entry = entries[token] else {
            lock.unlock()
            return
        }

        // Before the transfer starts the progress has no total yet; keep the expected size until then.
        if total > 0 {
            entry.totalBytes = total
        }
        entry.completedBytes = max(completed, 0)

        let isChanged = entries[token] != entry
        entries[token] = entry
        lock.unlock()

        if isChanged {
            changed()
        }
    }

    private func changed() {
        lock.lock()
        guard !sendScheduled else {
            lock.unlock()
            return
        }

        sendScheduled = true
        let now = DispatchTime.now()
        var deadline = now
        if let lastSentAt {
            let earliest = lastSentAt + interval
            if earliest > now {
                deadline = earliest
            }
        }
        lock.unlock()

        queue.asyncAfter(deadline: deadline) { [self] in
            flush(force: false)
        }
    }

    private func flush(force: Bool) {
        lock.lock()
        if !force {
            sendScheduled = false
        }
        lock.unlock()

        let json = snapshot()

        lock.lock()
        let isUnchanged = json == lastSentJson
        if !isUnchanged || force {
            lastSentJson = json
            lastSentAt = DispatchTime.now()
        }
        lock.unlock()

        if force || !isUnchanged {
            send(json)
        }
    }
}
