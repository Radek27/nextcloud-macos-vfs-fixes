//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

///
/// The folders whose last snapshot handed to the system offers "Remove Downloaded Items".
///
/// Filled whenever the system reads ``Item/userInfo`` of a folder. A folder not in here was either handed out without
/// the action or not handed out since this process started.
///
final class RemovableFolderSnapshots: @unchecked Sendable {
    private let lock = NSLock()
    private var identifiers = Set<NSFileProviderItemIdentifier>()

    func record(_ identifier: NSFileProviderItemIdentifier, removable: Bool) {
        lock.withLock {
            if removable {
                identifiers.insert(identifier)
            } else {
                identifiers.remove(identifier)
            }
        }
    }

    /// The given folders without those the system already shows with the action.
    func outdated(among folders: Set<NSFileProviderItemIdentifier>) -> Set<NSFileProviderItemIdentifier> {
        lock.withLock { folders.subtracting(identifiers) }
    }
}

///
/// Refreshes the folders above files that this Mac uploaded, and above items it moved, so they offer "Remove Downloaded Items".
///
/// An uploaded file is stored as downloaded right away, so ``MaterializedEnumerationObserver`` sees no change and never
/// refreshes its folders. A folder created here is handed to the system while it is still empty, and would keep saying
/// that there is nothing to remove.
///
/// The same goes for a folder that downloaded files were moved into, alone or within another folder.
///
/// Items are collected for a moment and handled together, because a folder or bundle uploads many in a row.
///
final class UploadedFilesRefresh: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Set<String>()
    private var runner: CoalescingRunner?

    ///
    /// - Parameters:
    ///     - delay: How long to collect items before refreshing their folders.
    ///     - folders: The folders above the given items which need a refresh.
    ///     - refresh: Asks the system to read one folder again.
    ///
    init(
        delay: Duration = .seconds(1),
        folders: @escaping @Sendable (Set<String>) -> Set<NSFileProviderItemIdentifier>,
        refresh: @escaping @Sendable (NSFileProviderItemIdentifier) async -> Void
    ) {
        runner = CoalescingRunner { [weak self] done in
            Task {
                defer { done() }
                try? await Task.sleep(for: delay)
                guard let self else { return }
                for folder in folders(self.takePending()) {
                    await refresh(folder)
                }
            }
        }
    }

    func fileUploaded(ocId: String) {
        add(ocId)
    }

    /// - Parameter ocId: A downloaded file, or a folder holding one.
    func itemMoved(ocId: String) {
        add(ocId)
    }

    private func add(_ ocId: String) {
        lock.withLock { _ = pending.insert(ocId) }
        runner?.request()
    }

    private func takePending() -> Set<String> {
        lock.withLock {
            defer { pending.removeAll() }
            return pending
        }
    }
}
