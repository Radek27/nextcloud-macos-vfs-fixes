//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// Knows which bundles have files being uploaded and how far they are, for the bundles the system sends as plain folders.
///
/// The system uploads the items inside such a bundle one by one. The bundle itself has no upload, so Finder shows
/// nothing on it, although it looks like a single file there. ``Item`` asks this tracker and presents a badge with the
/// progress until the last file is done.
///
/// The system hands over a few files at a time, so there are short gaps between them. A bundle counts as uploading until
/// no upload has been running for ``quietPeriod``. For the same reason the total is not known from the uploads: it is
/// measured with the `measure` closure, and again from time to time because files may still be copied into the bundle.
///
final class BundleUploadTracker: @unchecked Sendable {
    static let shared = BundleUploadTracker()

    ///
    /// The user defaults key of the bundles last presented as uploading. The system keeps the last state it was given, so
    /// after a restart of the extension during an upload they have to be presented again.
    ///
    static let defaultsKey = "uploadingBundles"

    ///
    /// The progress is presented in steps of this many percent. There is one badge per step, from 0 to 98,
    /// each with an entry in the property lists of the app and of the extension and an icon.
    ///
    static let percentStep = 2

    struct Status: Equatable {
        /// A multiple of ``percentStep`` below 100, or `nil` while the total is not known.
        let percent: Int?
    }

    typealias ChangeHandler = @Sendable (_ ocId: String) -> Void

    /// Returns the bytes in the bundle not on the server yet, including files being uploaded, or `nil` if unknown.
    typealias Measure = @Sendable () async -> Int64?

    private struct Upload {
        let bytes: Int64
        let progress: Progress

        var completedBytes: Double {
            Double(bytes) * min(max(progress.fractionCompleted, 0), 1)
        }
    }

    private struct State {
        var uploads = [UUID: Upload]()
        var finishedBytes: Int64 = 0
        var totalBytes: Int64?
        var idleSince: ContinuousClock.Instant?
        var presented = Status(percent: nil)

        var current: Status {
            guard let totalBytes, totalBytes > 0 else {
                return Status(percent: nil)
            }
            // A file replaced by one of the same size is not seen when measuring, so the uploads can be more than that.
            let total = max(totalBytes, finishedBytes + uploads.values.reduce(0) { $0 + $1.bytes })
            let completed = Double(finishedBytes) + uploads.values.reduce(0) { $0 + $1.completedBytes }
            let steps = Int(completed / Double(total) * 100) / BundleUploadTracker.percentStep
            return Status(percent: min(steps * BundleUploadTracker.percentStep, 100 - BundleUploadTracker.percentStep))
        }
    }

    private let quietPeriod: Duration
    private let updateInterval: Duration
    private let measureInterval: Duration
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var states = [String: State]()

    init(quietPeriod: Duration = .seconds(5), updateInterval: Duration = .seconds(1), measureInterval: Duration = .seconds(15), defaults: UserDefaults = .standard) {
        self.quietPeriod = quietPeriod
        self.updateInterval = updateInterval
        self.measureInterval = measureInterval
        self.defaults = defaults
    }

    ///
    /// How the bundle with this identifier is to be presented, or `nil` when no files inside it are being uploaded.
    ///
    func status(ocId: String) -> Status? {
        lock.withLock { states[ocId]?.presented }
    }

    ///
    /// Note the start of an upload of `bytes` inside the bundle. `onChange` is called when the ``status(ocId:)`` changes.
    ///
    /// - Returns: The token to pass to ``end(ocId:token:succeeded:)``.
    ///
    func begin(ocId: String, bytes: Int64, progress: Progress, measure: @escaping Measure, onChange: @escaping ChangeHandler) -> UUID {
        let token = UUID()
        let isNew = lock.withLock {
            let isNew = states[ocId] == nil
            states[ocId, default: State()].uploads[token] = Upload(bytes: max(bytes, 0), progress: progress)
            states[ocId]?.idleSince = nil
            if isNew {
                remember(ocId)
            }
            return isNew
        }

        if isNew {
            Task {
                await follow(ocId: ocId, measure: measure, onChange: onChange)
            }
        }
        return token
    }

    ///
    /// Note the end of an upload inside the bundle. A failed one is not counted, since the system tries it again.
    ///
    func end(ocId: String, token: UUID, succeeded: Bool) {
        lock.withLock {
            guard var state = states[ocId], let upload = state.uploads.removeValue(forKey: token) else {
                return
            }
            if succeeded {
                state.finishedBytes += upload.bytes
            }
            if state.uploads.isEmpty {
                state.idleSince = .now
            }
            states[ocId] = state
        }
    }

    ///
    /// The bundles an earlier process presented as uploading and which are not uploading now. Each is returned once.
    ///
    func takeLeftovers() -> [String] {
        lock.withLock {
            let stored = defaults.stringArray(forKey: Self.defaultsKey) ?? []
            let leftovers = stored.filter { states[$0] == nil }
            if !leftovers.isEmpty {
                store(stored.filter { states[$0] != nil })
            }
            return leftovers
        }
    }

    ///
    /// Report the changes of one bundle until its uploads are over.
    ///
    private func follow(ocId: String, measure: Measure, onChange: ChangeHandler) async {
        let clock = ContinuousClock()
        var nextMeasurement = clock.now
        var isFirst = true

        while true {
            if clock.now >= nextMeasurement {
                let start = clock.now
                let remaining = await measure()
                // A bundle with very many files takes longer to measure, so do it less often.
                nextMeasurement = clock.now + max(measureInterval, (clock.now - start) * 20)
                if let remaining {
                    lock.withLock {
                        if let finished = states[ocId]?.finishedBytes {
                            states[ocId]?.totalBytes = finished + remaining
                        }
                    }
                }
            }

            let (isChanged, isOver) = lock.withLock {
                guard let state = states[ocId] else {
                    return (false, true)
                }
                if let idleSince = state.idleSince, clock.now - idleSince >= quietPeriod {
                    states[ocId] = nil
                    forget(ocId)
                    return (true, true)
                }
                let current = state.current
                states[ocId]?.presented = current
                return (current != state.presented, false)
            }

            if isChanged || isFirst {
                onChange(ocId)
            }
            if isOver {
                return
            }
            isFirst = false
            try? await Task.sleep(for: updateInterval)
        }
    }

    // MARK: - Called with the lock held

    private func remember(_ ocId: String) {
        let stored = defaults.stringArray(forKey: Self.defaultsKey) ?? []
        if !stored.contains(ocId) {
            store(stored + [ocId])
        }
    }

    private func forget(_ ocId: String) {
        store((defaults.stringArray(forKey: Self.defaultsKey) ?? []).filter { $0 != ocId })
    }

    private func store(_ ocIds: [String]) {
        if ocIds.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults.set(ocIds, forKey: Self.defaultsKey)
        }
    }
}
