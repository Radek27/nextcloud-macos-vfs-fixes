//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// Knows which bundles have files being uploaded, for the bundles the system sends as plain folders.
///
/// The system uploads the items inside such a bundle one by one. The bundle itself has no upload, so Finder showed
/// nothing on it, although it looks like a single file there. ``Item`` asks this tracker and presents the bundle as
/// uploading until its last file is done.
///
/// The system hands over a few files at a time, so there are short gaps between them. A bundle counts as uploading until
/// no upload has started for ``quietPeriod``.
///
final class BundleUploadTracker: @unchecked Sendable {
    static let shared = BundleUploadTracker()

    ///
    /// The user defaults key of the bundles last presented as uploading. The system keeps the last state it was given, so
    /// after a restart of the extension during an upload they have to be presented again.
    ///
    static let defaultsKey = "uploadingBundles"

    typealias ChangeHandler = @Sendable (_ ocId: String) -> Void

    private struct State {
        var running = 0
        /// Changes with every start and end, so an older scheduled check does nothing.
        var revision = 0
        var onChange: ChangeHandler
    }

    private let quietPeriod: TimeInterval
    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "com.nextcloud.fileprovider.bundleuploadtracker")
    private let lock = NSLock()
    private var states = [String: State]()

    init(quietPeriod: TimeInterval = 5, defaults: UserDefaults = .standard) {
        self.quietPeriod = quietPeriod
        self.defaults = defaults
    }

    ///
    /// Whether files inside the bundle with this identifier are being uploaded.
    ///
    func isUploading(ocId: String) -> Bool {
        lock.withLock { states[ocId] != nil }
    }

    ///
    /// Note the start of an upload inside the bundle. `onChange` is called when the bundle starts and stops uploading.
    ///
    func begin(ocId: String, onChange: @escaping ChangeHandler) {
        let isNew = lock.withLock {
            let isNew = states[ocId] == nil
            var state = states[ocId] ?? State(onChange: onChange)
            state.running += 1
            state.revision += 1
            state.onChange = onChange
            states[ocId] = state
            if isNew {
                remember(ocId)
            }
            return isNew
        }

        if isNew {
            onChange(ocId)
        }
    }

    ///
    /// Note the end of an upload inside the bundle, whether it succeeded or failed.
    ///
    func end(ocId: String) {
        let revision: Int? = lock.withLock {
            guard var state = states[ocId], state.running > 0 else {
                return nil
            }
            state.running -= 1
            state.revision += 1
            states[ocId] = state
            return state.running == 0 ? state.revision : nil
        }

        guard let revision else {
            return
        }

        queue.asyncAfter(deadline: .now() + quietPeriod) { [self] in
            let finished: State? = lock.withLock {
                guard let state = states[ocId], state.revision == revision else {
                    return nil
                }
                states[ocId] = nil
                forget(ocId)
                return state
            }
            finished?.onChange(ocId)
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
