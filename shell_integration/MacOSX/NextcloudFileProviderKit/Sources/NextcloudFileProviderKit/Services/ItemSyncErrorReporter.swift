//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation

///
/// Keeps the items whose last upload, change or deletion failed, so the main app can list them in its activity view.
///
/// The extension reports `SYNC_FAILED` without saying which items failed. The main app then shows "Some files couldn't be synced!" with nothing to explain
/// it. This list fills that gap: an item is added when an operation on it fails and removed when a later operation on it succeeds.
///
/// The full list is sent each time it changes and whenever the app connects, so the app never keeps entries from an extension process that has ended.
///
final class ItemSyncErrorReporter: @unchecked Sendable {
    enum Operation {
        case createFile
        case createFolder
        case modifyContents
        case modifyMetadata
        case delete
    }

    struct Entry: Equatable, Codable {
        let identifier: String
        let relativePath: String
        let fileName: String
        let reason: String
    }

    ///
    /// The most entries sent to the app, so a mass failure does not flood the activity view. The total count is sent along.
    ///
    static let maximumReportedEntries = 100

    private let lock = NSLock()
    private var entries = [String: Entry]()
    private var order = [String]()

    ///
    /// Record a failed operation. Returns `false` when the error is not worth listing or the entry is unchanged.
    ///
    func record(identifier: NSFileProviderItemIdentifier, relativePath: String, fileName: String, operation: Operation, error: Error, detail: String? = nil) -> Bool {
        guard let reason = Self.reason(for: error, operation: operation, detail: detail) else {
            return false
        }

        let entry = Entry(identifier: identifier.rawValue, relativePath: relativePath, fileName: fileName, reason: reason)

        lock.lock()
        defer { lock.unlock() }

        if entries[entry.identifier] == entry {
            return false
        }

        if entries[entry.identifier] == nil {
            order.append(entry.identifier)
        }

        entries[entry.identifier] = entry
        return true
    }

    ///
    /// Forget an item after a successful operation on it. Returns `true` when it was listed.
    ///
    func clear(identifier: NSFileProviderItemIdentifier) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard entries.removeValue(forKey: identifier.rawValue) != nil else {
            return false
        }

        order.removeAll { $0 == identifier.rawValue }
        return true
    }

    ///
    /// Forget every entry for which `isResolved` returns `true`. Returns how many were removed.
    ///
    /// `isResolved` runs without the lock: it queries the database, which can take long while another thread writes, and
    /// every failing or succeeding operation needs the lock. An entry that changed meanwhile failed again and is kept.
    ///
    func prune(where isResolved: (Entry) -> Bool) -> Int {
        let candidates = lock.withLock { Array(entries.values) }.filter(isResolved)

        lock.lock()
        defer { lock.unlock() }

        let resolved = Set(candidates.filter { entries[$0.identifier] == $0 }.map(\.identifier))

        guard !resolved.isEmpty else {
            return 0
        }

        for identifier in resolved {
            entries.removeValue(forKey: identifier)
        }

        order.removeAll { resolved.contains($0) }
        return resolved.count
    }

    ///
    /// The current list as JSON, newest last, capped at ``maximumReportedEntries``, together with the total count.
    ///
    func snapshot() -> (json: String, totalCount: Int) {
        lock.lock()
        let listed = order.suffix(Self.maximumReportedEntries).compactMap { entries[$0] }
        let totalCount = entries.count
        lock.unlock()

        guard let data = try? JSONEncoder().encode(listed), let json = String(data: data, encoding: .utf8) else {
            return ("[]", totalCount)
        }

        return (json, totalCount)
    }

    private let publishLock = NSLock()

    ///
    /// Take a snapshot and hand it to `send`, one at a time, so two concurrent changes cannot deliver an older list after a newer one.
    ///
    func publish(_ send: (_ json: String, _ totalCount: Int) -> Void) {
        publishLock.lock()
        defer { publishLock.unlock() }

        let (json, totalCount) = snapshot()
        send(json, totalCount)
    }

    ///
    /// The localized explanation shown in the activity view, or `nil` for errors that are already reported another way or resolve by themselves.
    ///
    static func reason(for error: Error, operation: Operation, detail: String? = nil) -> String? {
        let nsError = error as NSError

        if nsError.domain == NSFileProviderErrorDomain, let code = NSFileProviderError.Code(rawValue: nsError.code) {
            switch code {
                case .excludedFromSync, .insufficientQuota:
                    // Reported with their own activity entries.
                    return nil
                case .serverUnreachable, .notAuthenticated:
                    // Account-wide states shown by the account status, and retried by the system.
                    return nil
                case .noSuchItem:
                    // The system resolves this by itself.
                    return nil
                default:
                    break
            }
        }

        let action = actionText(for: operation)
        let cause: String

        if nsError.domain == NSFileProviderErrorDomain, nsError.code == NSFileProviderError.Code.filenameCollision.rawValue {
            cause = NSLocalizedString(
                "ItemSyncError.FilenameCollision",
                bundle: .module,
                value: "An item with the same name already exists on the server.",
                comment: "Activity-view explanation when the server already has an item with the same name."
            )
        } else if nsError.domain == NSCocoaErrorDomain, nsError.code == CocoaError.xpcConnectionReplyInvalid.rawValue {
            // See `FileProviderExtension.unresolvedParentMutationError`.
            cause = NSLocalizedString(
                "ItemSyncError.UnresolvedParent",
                bundle: .module,
                value: "Its folder is not known to the server yet.",
                comment: "Activity-view explanation when the parent folder of an item could not be found."
            )
        } else if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteUnknownError {
            // A condition that ends by itself, see `NKError.transientItemError`.
            let format = NSLocalizedString(
                "ItemSyncError.Transient",
                bundle: .module,
                value: "%@ It will be tried again automatically.",
                comment: "Activity-view explanation for an error that is retried. The placeholder is the server's message."
            )
            cause = String(format: format, sentence(nsError.localizedDescription))
        } else if let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            cause = sentence(detail)
        } else if nsError.domain == NSFileProviderErrorDomain, nsError.code == NSFileProviderError.Code.cannotSynchronize.rawValue {
            cause = NSLocalizedString(
                "ItemSyncError.CannotSynchronize",
                bundle: .module,
                value: "The server returned an error. It will be tried again when the item changes.",
                comment: "Activity-view explanation when the server refused an operation without a more specific reason."
            )
        } else {
            cause = sentence(nsError.localizedDescription)
        }

        return "\(action) \(cause)"
    }

    private static func actionText(for operation: Operation) -> String {
        switch operation {
            case .createFile:
                NSLocalizedString("ItemSyncError.Action.CreateFile", bundle: .module, value: "Could not upload the file.", comment: "Activity-view prefix when uploading a new file failed.")
            case .createFolder:
                NSLocalizedString("ItemSyncError.Action.CreateFolder", bundle: .module, value: "Could not create the folder on the server.", comment: "Activity-view prefix when creating a folder on the server failed.")
            case .modifyContents:
                NSLocalizedString("ItemSyncError.Action.ModifyContents", bundle: .module, value: "Could not upload the changes.", comment: "Activity-view prefix when uploading changed contents failed.")
            case .modifyMetadata:
                NSLocalizedString("ItemSyncError.Action.ModifyMetadata", bundle: .module, value: "Could not rename or move the item on the server.", comment: "Activity-view prefix when renaming or moving an item on the server failed.")
            case .delete:
                NSLocalizedString("ItemSyncError.Action.Delete", bundle: .module, value: "Could not delete the item on the server.", comment: "Activity-view prefix when deleting an item on the server failed.")
        }
    }

    private static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last, !".!?".contains(last) else {
            return trimmed
        }
        return trimmed + "."
    }
}
