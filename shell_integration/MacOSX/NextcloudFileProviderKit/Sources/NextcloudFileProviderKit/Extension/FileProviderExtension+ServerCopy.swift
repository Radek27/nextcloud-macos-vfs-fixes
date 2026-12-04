//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider

///
/// Handlers for the Finder actions "Copy on Server", "Paste Here on Server" and "Duplicate on Server" (see ``ServerCopy``).
///
extension FileProviderExtension {
    ///
    /// Remember the selected items so "Paste Here on Server" can copy them later. Nothing is sent to the server yet.
    ///
    func performCopyOnServerAction(
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @Sendable @escaping ((any Error)?) -> Void
    ) -> Progress {
        guard let dbManager else {
            logger.error("Cannot remember items for a server-side copy because the database is not available.")
            completionHandler(NSFileProviderError(.cannotSynchronize))
            return Progress()
        }

        let entries = copyableMetadata(itemIdentifiers, dbManager: dbManager).map {
            ServerCopyClipboard.Entry(ocId: $0.ocId, remotePath: $0.remotePath(), fileName: $0.fileName, directory: $0.directory)
        }

        guard !entries.isEmpty else {
            logger.error("None of the selected items can be copied on the server.")
            completionHandler(NSFileProviderError(.noSuchItem))
            return Progress()
        }

        do {
            try ServerCopyClipboard(domainIdentifier: domain.identifier.rawValue, entries: entries).save(to: .standard)
            logger.info("Remembered items for a server-side copy.", [.domain: domain.identifier.rawValue, .name: entries.map(\.fileName).joined(separator: ", ")])
            completionHandler(nil)
        } catch {
            logger.error("Could not remember items for a server-side copy.", [.error: error])
            completionHandler(error)
        }

        return Progress()
    }

    ///
    /// Copy the items remembered by "Copy on Server" into the selected folder, on the server. A selected file stands for
    /// the folder it is in; all selected items must lead to the same folder.
    ///
    func performPasteOnServerAction(
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @Sendable @escaping ((any Error)?) -> Void
    ) -> Progress {
        guard let ncAccount else {
            logger.error("Cannot paste on the server because the account is not set up yet.")
            completionHandler(NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let dbManager else {
            logger.error("Cannot paste on the server because the database is not available.")
            completionHandler(NSFileProviderError(.cannotSynchronize))
            return Progress()
        }

        guard let clipboard = ServerCopyClipboard.load(from: .standard), !clipboard.entries.isEmpty else {
            completionHandler(ServerCopyError.clipboardEmpty)
            return Progress()
        }

        guard clipboard.domainIdentifier == domain.identifier.rawValue else {
            completionHandler(ServerCopyError.clipboardFromOtherAccount)
            return Progress()
        }

        let progress = Progress(totalUnitCount: Int64(clipboard.entries.count))

        Task {
            var targets = [Item]()

            for identifier in itemIdentifiers {
                guard let selected = await Item.storedItem(identifier: identifier, account: ncAccount, remoteInterface: ncKit, dbManager: dbManager, log: log) else {
                    continue
                }

                let target = selected.metadata.directory
                    ? selected
                    : await Item.storedItem(identifier: selected.parentItemIdentifier, account: ncAccount, remoteInterface: ncKit, dbManager: dbManager, log: log)

                if let target, !targets.contains(where: { $0.itemIdentifier == target.itemIdentifier }) {
                    targets.append(target)
                }
            }

            guard targets.count == 1, let target = targets.first, ServerCopy.canPaste(into: target) else {
                logger.error("Cannot paste on the server because the selection does not lead to one writable folder.", [.item: itemIdentifiers.first])
                completionHandler(ServerCopyError.notAFolder)
                return
            }

            let requests = clipboard.requests(pastingInto: target.metadata.remotePath(), dbManager: dbManager)
            await runServerCopies(requests, style: .keepBoth, account: ncAccount, dbManager: dbManager, progress: progress, completionHandler: completionHandler)
        }

        return progress
    }

    ///
    /// Copy each selected item next to itself ("name copy.ext"), on the server.
    ///
    func performDuplicateOnServerAction(
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @Sendable @escaping ((any Error)?) -> Void
    ) -> Progress {
        guard let ncAccount else {
            logger.error("Cannot duplicate on the server because the account is not set up yet.")
            completionHandler(NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let dbManager else {
            logger.error("Cannot duplicate on the server because the database is not available.")
            completionHandler(NSFileProviderError(.cannotSynchronize))
            return Progress()
        }

        let requests = copyableMetadata(itemIdentifiers, dbManager: dbManager).map {
            ServerCopy.Request(source: ServerCopy.Source(metadata: $0), destinationServerUrl: $0.serverUrl)
        }

        guard !requests.isEmpty else {
            logger.error("None of the selected items can be duplicated on the server.")
            completionHandler(NSFileProviderError(.noSuchItem))
            return Progress()
        }

        let progress = Progress(totalUnitCount: Int64(requests.count))

        Task {
            await runServerCopies(requests, style: .duplicate, account: ncAccount, dbManager: dbManager, progress: progress, completionHandler: completionHandler)
        }

        return progress
    }

    private func copyableMetadata(_ itemIdentifiers: [NSFileProviderItemIdentifier], dbManager: FilesDatabaseManager) -> [SendableItemMetadata] {
        itemIdentifiers
            .filter { $0 != .rootContainer && $0 != .trashContainer }
            .compactMap { dbManager.itemMetadata($0) }
            .filter(ServerCopy.canCopy)
    }

    private func runServerCopies(
        _ requests: [ServerCopy.Request],
        style: ServerCopy.NamingStyle,
        account: Account,
        dbManager: FilesDatabaseManager,
        progress: Progress,
        completionHandler: @Sendable @escaping ((any Error)?) -> Void
    ) async {
        let outcome = await ServerCopy.perform(requests, style: style, account: account, remoteInterface: ncKit, dbManager: dbManager, logger: logger)
        progress.completedUnitCount = progress.totalUnitCount

        // Folders that Finder shows must report the new items; the server's push notification would also do this, but
        // only when notify_push is installed and only after it arrives. Unlisted folders are read fresh when opened.
        let shownFolders = Set(outcome.changedServerUrls.compactMap { dbManager.serverCopyVisitedFolderOcId(atRemotePath: $0, account: account) })

        if !shownFolders.isEmpty {
            notifyChange(inFolders: shownFolders)
        }

        logger.info("Server-side copy finished.", [.url: outcome.createdRemotePaths.joined(separator: ", "), .error: outcome.error?.localizedDescription])
        completionHandler(outcome.error)
    }
}
