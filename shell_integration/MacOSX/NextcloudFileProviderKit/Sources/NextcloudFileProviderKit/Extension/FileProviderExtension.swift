//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import NextcloudFileProviderXPC
import NextcloudKit
import OSLog

///
/// The file provider replicated extension implementation.
///
/// `public` so the runtime can locate this principal class via the package's module name
/// (referenced from `Info.plist`'s `NSExtensionPrincipalClass`).
///
@objc public final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    ///
    /// The file provider domain managed by this file provider extension implementation.
    ///
    let domain: NSFileProviderDomain

    ///
    /// The password of the account, cached for when the main app cannot hand it over.
    ///
    let keychain: Keychain
    let log: any FileProviderLogging
    let logger: FileProviderLogger

    ///
    /// The file provider manager for the domain managed by this extension implementation.
    ///
    let manager: NSFileProviderManager?

    ///
    /// Observation of the process-global `blockSync` user default, used only to notice when synchronization is unblocked.
    ///
    /// See ``observeBlockSync()`` for why the gates do not depend on this.
    ///
    var blockSyncObservation: NSKeyValueObservation?

    // MARK: XPC

    ///
    /// The remote object proxy to interact with the app.
    ///
    /// This is updated by the `NSXPCListenerDelegate` implementation.
    ///
    var app: (any AppProtocol)?

    ///
    /// Connections established by the `NSXPCListenerDelegate` extension on this type.
    ///
    /// The individual interr
    ///
    var connections = Set<NSXPCConnection>()

    public var listener = NSXPCListener.anonymous()
    public let serviceName = NSFileProviderServiceName("com.nextcloud.desktopclient.ClientCommunicationService")

    ///
    /// NextcloudKit instance used by this file provider extension object.
    ///
    let ncKit: NextcloudKit
    var thumbnailFetcher = NextcloudFileProviderKit.fetchThumbnails

    var ncAccount: Account?
    var dbManager: FilesDatabaseManager?
    var ignoredFiles: IgnoredFilesMatcher?
    lazy var ncKitBackground = NKBackground(nkCommonInstance: ncKit.nkCommonInstance)

    var syncActions = Set<UUID>()
    var errorActions = Set<UUID>()
    var actionsLock = NSLock()

    ///
    /// The items whose last operation failed, listed in the app's activity view. See ``ItemSyncErrorReporter``.
    ///
    let itemSyncErrors = ItemSyncErrorReporter()

    ///
    /// The files being uploaded or downloaded right now, shown with their progress in the app. See ``TransferReporter``.
    ///
    lazy var transfers = TransferReporter { [weak self] json in
        guard let self else {
            return
        }

        app?.reportTransfers?(json, forDomainIdentifier: domain.identifier.rawValue)
    }

    ///
    /// Refreshes the folders above uploaded files and moved items, so they offer "Remove Downloaded Items". See ``UploadedFilesRefresh``.
    ///
    private(set) lazy var uploadedFilesRefresh = UploadedFilesRefresh { [weak self] ocIds in
        guard let dbManager = self?.dbManager else {
            return []
        }

        return dbManager.removableFolderSnapshots.outdated(among: dbManager.ancestorContainerIdentifiers(ofFileItemsWithOcIds: ocIds, includingFolders: true))
    } refresh: { [weak self] folder in
        await self?.refreshFolder(folder)
    }

    // Serialization state for `setupDomainAccount(…)`. See the method for details.
    private let setupLock = NSLock()
    private var pendingAccount: Account?
    private var setupChain: Task<Void, Never> = Task {}

    ///
    /// Incremented by ``removeAccount()``, so setups queued or running before it neither store nor publish their account.
    ///
    private(set) var setupGeneration = 0

    // Waiters parked in `awaitAccount(…)` until `ncAccount` is published.
    private let accountReadyLock = NSLock()
    private var accountReadyWaiters = [UUID: CheckedContinuation<Void, Never>]()

    /// Whether or not we are going to recursively scan new folders when they are discovered.
    /// Apple's recommendation is that we should always scan the file hierarchy fully.
    /// This does lead to long load times when a file provider domain is initially configured.
    /// We can instead do a fast enumeration where we only scan folders as the user navigates through
    /// them, thereby avoiding this issue; the trade-off is that we will be unable to detect
    /// materialized file moves to unexplored folders, therefore deleting the item when we could have
    /// just moved it instead.
    ///
    /// Since it's not desirable to cancel a long recursive enumeration half-way through, we do the
    /// fast enumeration by default. We prompt the user on the client side to run a proper, full
    /// enumeration if they want for safety.
    lazy var config = FileProviderDomainDefaults(identifier: domain.identifier, log: log)

    public required convenience init(domain: NSFileProviderDomain) {
        // The containing application must create a domain using
        // `NSFileProviderManager.add(_:, completionHandler:)`. The system will then launch the
        // application extension process, call `FileProviderExtension.init(domain:)` to instantiate
        // the extension for that domain, and call methods on the instance.
        self.init(domain: domain, ncKit: .shared)
    }

    ///
    /// Configure NextcloudKit's shared log manager once per process. Its configuration is not synchronised, and one
    /// process can create several extension instances at once (one per domain, or parallel tests); concurrent
    /// reconfiguration corrupted the shared log directory URL and hung the process. A static constant is initialised
    /// exactly once, even under concurrent access.
    ///
    private static let nextcloudKitLoggingConfigured: Void = {
        #if DEBUG
            NKLogFileManager.configure(logLevel: .verbose)
        #else
            NKLogFileManager.configure(logLevel: .normal)
        #endif
    }()

    init(domain: NSFileProviderDomain, ncKit: NextcloudKit) {
        self.domain = domain
        manager = NSFileProviderManager(for: domain)

        // Set up logging.
        log = FileProviderLog(fileProviderDomainIdentifier: domain.identifier)
        logger = FileProviderLogger(category: "FileProviderExtension", log: log)
        logger.debug("Initializing with domain identifier.", [.domain: domain.identifier.rawValue])

        // Set up NextcloudKit.
        self.ncKit = ncKit

        _ = Self.nextcloudKitLoggingConfigured

        logger.info("NextcloudKit logging configured.", [.url: NKLogFileManager.shared.currentLogFileURL()])
        keychain = Keychain(domain: domain, log: log)
        super.init()
        _ = itemSyncErrorsReport
        _ = uploadedFilesRefresh
        observeBlockSync()
    }

    public func invalidate() {
        logger.debug("File provider extension process is being invalidated.")
        blockSyncObservation?.invalidate()
        blockSyncObservation = nil
    }

    func insertSyncAction(_ actionId: UUID) {
        logger.debug("Inserting synchronization action.", [.item: actionId])

        actionsLock.lock()
        let oldActions = syncActions
        syncActions.insert(actionId)
        let runningActionCount = syncActions.count
        actionsLock.unlock()
        dbManager?.itemJobActivity.setRunningJobCount(runningActionCount)
        updatedSyncStateReporting(oldActions: oldActions)
    }

    func insertErrorAction(_ actionId: UUID) {
        logger.debug("Inserting error action.", [.item: actionId])

        actionsLock.lock()
        let oldActions = syncActions
        syncActions.remove(actionId)
        errorActions.insert(actionId)
        let runningActionCount = syncActions.count
        actionsLock.unlock()
        dbManager?.itemJobActivity.setRunningJobCount(runningActionCount)
        updatedSyncStateReporting(oldActions: oldActions)
    }

    ///
    /// End an action that was turned away only because setup has not finished yet (no account, ignore list or
    /// database). The caller answers `.notAuthenticated`, and the system retries it once setup calls
    /// `signalErrorResolved(.notAuthenticated)`, so this is not a failure. Counting it in ``errorActions`` would
    /// report `SYNC_FAILED` and show an error while the app is still connecting after launch.
    ///
    func endActionWaitingForSetup(_ actionId: UUID) {
        removeSyncAction(actionId)
    }

    func removeSyncAction(_ actionId: UUID) {
        logger.debug("Removing synchronization action.", [.item: actionId])

        actionsLock.lock()
        let oldActions = syncActions
        syncActions.remove(actionId)
        errorActions.remove(actionId)
        let runningActionCount = syncActions.count
        actionsLock.unlock()
        dbManager?.itemJobActivity.setRunningJobCount(runningActionCount)
        updatedSyncStateReporting(oldActions: oldActions)
    }

    // The framework treats a synchronization error from a mutation as terminal.
    private static let unresolvedParentMutationError = CocoaError(
        .xpcConnectionReplyInvalid,
        userInfo: [NSUnderlyingErrorKey: NSFileProviderError(.cannotSynchronize) as NSError]
    )

    // MARK: - NSFileProviderReplicatedExtension protocol methods

    public func item(for identifier: NSFileProviderItemIdentifier, request _: NSFileProviderRequest, completionHandler: @Sendable @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        logger.debug("Received request for item.", [.item: identifier])

        let progress = Progress(totalUnitCount: 1)

        Task {
            // Same startup race as `fetchContents`, where answering `notAuthenticated` would
            // make the framework treat the item as unreachable rather than not-ready-yet.
            let ncAccount: Account

            do {
                ncAccount = try await awaitAccount()
            } catch {
                logger.error("Not fetching item because account was never set up.", [.item: identifier])
                progress.finish()
                completionHandler(nil, NSFileProviderError(.notAuthenticated))
                return
            }

            guard let dbManager else {
                logger.debug("Not fetching item because database is unavailable.", [.item: identifier])
                progress.finish()
                completionHandler(nil, NSFileProviderError(.notAuthenticated))
                return
            }

            do {
                let item = try await Item.resolveStoredItem(
                    identifier: identifier,
                    account: ncAccount,
                    remoteInterface: ncKit,
                    dbManager: dbManager,
                    includeDeleted: false,
                    log: log
                )
                progress.finish()
                completionHandler(item, nil)
            } catch {
                progress.finish()
                completionHandler(nil, error)
            }
        }

        return progress
    }

    public func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?, request _: NSFileProviderRequest, completionHandler: @Sendable @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        guard !blockSync else {
            logger.info("Not fetching contents of item because synchronization is blocked.", [.item: itemIdentifier])
            completionHandler(nil, nil, NSFileProviderError(.serverUnreachable))

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)
        logger.debug("Received request to fetch contents of item.", [.item: itemIdentifier])

        let requestedContentVersion = requestedVersion?.contentVersion
        let progress = Progress()

        Task {
            // Wait for the account rather than failing outright: the system starts this process and
            // begins requesting content before the main app has handed the account over, and a
            // rejected fetch is a download the framework may never ask for again.
            let ncAccount: Account

            do {
                ncAccount = try await awaitAccount()
            } catch {
                logger.error("Not fetching contents for item because account was never set up.", [.item: itemIdentifier])
                endActionWaitingForSetup(actionId)
                progress.finish()
                completionHandler(nil, nil, NSFileProviderError(.notAuthenticated))
                return
            }

            guard let dbManager else {
                logger.debug("Not fetching contents for item because database is unavailable.", [.item: itemIdentifier])
                endActionWaitingForSetup(actionId)
                // Retried once the setup signals that `.notAuthenticated` is resolved, unlike `.cannotSynchronize`.
                progress.finish()
                completionHandler(nil, nil, NSFileProviderError(.notAuthenticated))
                return
            }

            let item: Item
            do {
                item = try await Item.resolveStoredItem(
                    identifier: itemIdentifier,
                    account: ncAccount,
                    remoteInterface: ncKit,
                    dbManager: dbManager,
                    log: log
                )
            } catch {
                logger.error("Could not resolve the item to fetch its contents.", [.item: itemIdentifier, .error: error])
                progress.finish()
                completionHandler(nil, nil, error)
                insertErrorAction(actionId)
                return
            }

            // The system names a version for files with a resource fork, although its documentation says it never does.
            guard item.canProvideContents(ofVersion: requestedContentVersion) else {
                logger.info("The requested version of the item is not the current one any more.", [.item: itemIdentifier])
                removeSyncAction(actionId)
                // Makes the system learn the current version, which it can then ask for.
                signalEnumerator { _ in }
                progress.finish()
                completionHandler(nil, nil, NSFileProviderError(.versionNoLongerAvailable))
                return
            }

            let transfer = item.metadata.directory ? nil : transfers.begin(
                identifier: itemIdentifier,
                relativePath: relativePath(of: item.metadata, account: ncAccount),
                fileName: item.metadata.fileName,
                direction: .download,
                expectedBytes: item.metadata.size,
                progress: progress
            )
            let (localUrl, updatedItem, error) = await item.fetchContents(domain: self.domain, progress: progress, dbManager: dbManager)
            let cancelledByApp = transfer.map { transfers.end($0) } ?? false
            removeSyncAction(actionId)

            if cancelledByApp, error != nil {
                logger.info("Download cancelled from the app.", [.item: itemIdentifier])
                progress.finish()
                completionHandler(nil, nil, cancelledTransferError())
                return
            }

            progress.finish()
            completionHandler(localUrl, updatedItem, error)
        }

        return progress
    }

    public func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options _: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @Sendable @escaping (
            NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?
        ) -> Void
    ) -> Progress {
        guard !blockSync else {
            logger.info("Not creating item because synchronization is blocked.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])
            completionHandler(itemTemplate, [], false, NSFileProviderError(.serverUnreachable))

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)
        logger.debug("Received request to create item.", [.item: itemTemplate.itemIdentifier, .name: itemTemplate.filename])

        guard let ncAccount else {
            logger.debug("Not creating item because account is not set up yet.", [.item: itemTemplate.itemIdentifier])
            endActionWaitingForSetup(actionId)
            completionHandler(itemTemplate, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let ignoredFiles else {
            logger.debug("Not creating item because ignore list not set up yet.", [.item: itemTemplate.itemIdentifier])
            endActionWaitingForSetup(actionId)
            completionHandler(itemTemplate, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let dbManager else {
            logger.debug("Not creating item because database is unavailable.", [.item: itemTemplate.itemIdentifier])
            endActionWaitingForSetup(actionId)
            // Retried once the setup signals that `.notAuthenticated` is resolved, unlike `.cannotSynchronize`.
            completionHandler(itemTemplate, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        let progress = Progress()
        Task {
            let transfer = url == nil || Self.isDirectory(itemTemplate) ? nil : transfers.begin(
                identifier: itemTemplate.itemIdentifier,
                relativePath: relativePath(parent: itemTemplate.parentItemIdentifier, fileName: itemTemplate.filename, account: ncAccount, dbManager: dbManager),
                fileName: itemTemplate.filename,
                direction: .upload,
                expectedBytes: itemTemplate.documentSize??.int64Value ?? 0,
                progress: progress
            )

            let bundleUpload = transfer == nil ? nil : beginBundleUpload(
                parent: itemTemplate.parentItemIdentifier,
                bytes: itemTemplate.documentSize??.int64Value ?? 0,
                progress: progress,
                account: ncAccount,
                dbManager: dbManager
            )

            let (item, error) = await Item.create(
                basedOn: itemTemplate,
                fields: fields,
                contents: url,
                request: request,
                domain: self.domain,
                account: ncAccount,
                remoteInterface: ncKit,
                ignoredFiles: ignoredFiles,
                progress: progress,
                dbManager: dbManager,
                appProxy: app,
                log: log
            )
            endBundleUpload(bundleUpload, succeeded: error == nil)

            if transfer.map({ transfers.end($0) }) == true, error != nil {
                // Cancelled because the user paused synchronization: not a failure, the system asks again after resuming.
                logger.info("Upload cancelled from the app.", [.item: itemTemplate.itemIdentifier])
                removeSyncAction(actionId)
                progress.finish()
                completionHandler(nil, [], false, cancelledTransferError())
                return
            }

            if let error {
                if let fileProviderError = error as? NSFileProviderError, fileProviderError.code == .excludedFromSync {
                    removeSyncAction(actionId)
                    clearItemSyncError(identifier: itemTemplate.itemIdentifier)
                } else if isOutsideFiles(folder: itemTemplate.parentItemIdentifier, account: ncAccount, dbManager: dbManager) {
                    // Refused because its folder is in the trash, not failed. The system asks again once the folder is restored.
                    removeSyncAction(actionId)
                    clearItemSyncError(identifier: itemTemplate.itemIdentifier)
                } else {
                    insertErrorAction(actionId)
                    recordItemSyncError(
                        identifier: itemTemplate.itemIdentifier,
                        relativePath: relativePath(parent: itemTemplate.parentItemIdentifier, fileName: itemTemplate.filename, account: ncAccount, dbManager: dbManager),
                        fileName: itemTemplate.filename,
                        operation: itemTemplate.contentType == .folder ? .createFolder : .createFile,
                        error: error
                    )
                    signalEnumerator(completionHandler: { _ in })
                }
            } else {
                removeSyncAction(actionId)
                clearItemSyncError(identifier: itemTemplate.itemIdentifier)
            }

            logger.debug("Calling item creation completion handler.", [.item: item?.itemIdentifier, .name: item?.filename, .error: error])

            progress.finish()
            completionHandler(
                item ?? itemTemplate,
                NSFileProviderItemFields(),
                item?.shouldFetchContent ?? false,
                error
            )
            refreshFolders(ofUploaded: item, error: error)
        }
        return progress
    }

    public func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @Sendable @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        // An item was modified on disk, process the item's modification
        // TODO: Handle finder things like tags, other possible item changed fields
        guard !blockSync else {
            logger.info("Not modifying item because synchronization is blocked.", [.item: item.itemIdentifier])
            completionHandler(item, [], false, NSFileProviderError(.serverUnreachable))

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)

        let identifier = item.itemIdentifier
        logger.debug("Received request to modify item.", [.item: item.itemIdentifier])

        guard let ncAccount else {
            logger.debug("Not modifying item because account not set up yet.", [.item: identifier])
            endActionWaitingForSetup(actionId)
            completionHandler(item, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let ignoredFiles else {
            logger.debug("Not modifying item because ignore list not set up yet.", [.item: identifier])
            endActionWaitingForSetup(actionId)
            completionHandler(item, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let dbManager else {
            logger.debug("Not modifying item because the database is unavailable.")
            endActionWaitingForSetup(actionId)
            // Retried once the setup signals that `.notAuthenticated` is resolved, unlike `.cannotSynchronize`.
            completionHandler(item, [], false, NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        let progress = Progress()

        Task {
            let existingItem: Item
            do {
                existingItem = try await Item.resolveStoredItem(
                    identifier: identifier,
                    account: ncAccount,
                    remoteInterface: ncKit,
                    dbManager: dbManager,
                    unresolvedParentError: Self.unresolvedParentMutationError,
                    log: log
                )
            } catch {
                logger.error("Could not resolve the item for modification.", [.item: identifier, .error: error])
                insertErrorAction(actionId)
                recordItemSyncError(
                    identifier: identifier,
                    relativePath: relativePath(parent: item.parentItemIdentifier, fileName: item.filename, account: ncAccount, dbManager: dbManager),
                    fileName: item.filename,
                    operation: changedFields.contains(.contents) ? .modifyContents : .modifyMetadata,
                    error: error
                )
                progress.finish()
                completionHandler(item, [], false, error)
                return
            }

            let transfer = !changedFields.contains(.contents) || newContents == nil || Self.isDirectory(item) ? nil : transfers.begin(
                identifier: identifier,
                relativePath: relativePath(of: existingItem.metadata, account: ncAccount),
                fileName: item.filename,
                direction: .upload,
                expectedBytes: item.documentSize??.int64Value ?? 0,
                progress: progress
            )

            let bundleUpload = transfer == nil ? nil : beginBundleUpload(
                parent: existingItem.parentItemIdentifier,
                bytes: item.documentSize??.int64Value ?? 0,
                progress: progress,
                account: ncAccount,
                dbManager: dbManager
            )

            let movesToTrash = changedFields.contains(.parentItemIdentifier) && item.parentItemIdentifier == .trashContainer
            let restoresFromTrash = changedFields.contains(.parentItemIdentifier) && item.parentItemIdentifier != .trashContainer && existingItem.metadata.isTrashed

            if movesToTrash, existingItem.metadata.directory {
                // The system goes on creating the items copied into a folder after the user moved it to the trash, so
                // everything would upload just to be trashed. Stop the uploads running under it; they fail with the
                // retryable cancel error, and their retries are refused by Item.create while the folder is in the trash.
                let cancelled = transfers.cancel(under: relativePath(of: existingItem.metadata, account: ncAccount))
                if cancelled > 0 {
                    logger.info("Cancelled \(cancelled) upload(s) into a folder moved to the trash.", [.item: identifier, .name: existingItem.filename])
                }
            }

            var (modifiedItem, error) = await existingItem.modify(
                itemTarget: item,
                baseVersion: baseVersion,
                changedFields: changedFields,
                contents: newContents,
                options: options,
                request: request,
                ignoredFiles: ignoredFiles,
                domain: domain,
                progress: progress,
                dbManager: dbManager,
                appProxy: app
            )
            endBundleUpload(bundleUpload, succeeded: error == nil)

            if error == nil, let changed = modifiedItem, !existingItem.isFolderModeLink {
                // Inside an app synced in folder mode: keep the executable bit and update the app's manifest.
                modifiedItem = await Item.completeFolderModeChange(previous: existingItem.metadata, modified: changed, itemTarget: item, changedFields: changedFields, dbManager: dbManager)
            }

            if transfer.map({ transfers.end($0) }) == true, error != nil {
                // Cancelled because the user paused synchronization: not a failure, the system asks again after resuming.
                logger.info("Upload cancelled from the app.", [.item: identifier])
                removeSyncAction(actionId)
                progress.finish()
                completionHandler(nil, [], false, cancelledTransferError())
                return
            }

            if let error {
                insertErrorAction(actionId)
                // The upload paths store the server's own message on the item. Other paths leave an older message there.
                let sessionError = changedFields.contains(.contents) ? dbManager.itemMetadata(identifier)?.sessionError : nil
                recordItemSyncError(
                    identifier: identifier,
                    relativePath: relativePath(of: existingItem.metadata, account: ncAccount),
                    fileName: item.filename,
                    operation: changedFields.contains(.contents) ? .modifyContents : .modifyMetadata,
                    error: error,
                    detail: sessionError
                )
                signalEnumerator(completionHandler: { _ in })
            } else {
                removeSyncAction(actionId)
                clearItemSyncError(identifier: identifier)

                if restoresFromTrash, existingItem.metadata.directory {
                    // Creates refused while the folder was in the trash wait for this signal (cannotSynchronize).
                    NSFileProviderManager(for: domain)?.signalErrorResolved(NSFileProviderError(.cannotSynchronize)) { error in
                        if let error {
                            self.logger.error("Could not ask for the items refused in the trash again.", [.error: error])
                        }
                    }
                }
            }

            logger.debug("Calling item modification completion handler.", [.item: item.itemIdentifier, .name: item.filename, .error: error])
            progress.finish()
            completionHandler(modifiedItem ?? item, [], modifiedItem?.shouldFetchContent ?? false, error)
            if changedFields.contains(.contents) {
                refreshFolders(ofUploaded: modifiedItem, error: error)
            }
            if changedFields.contains(.parentItemIdentifier) {
                refreshFolders(ofMoved: modifiedItem, error: error)
            }
        }

        return progress
    }

    /// Let the folders above an item that was just moved offer "Remove Downloaded Items".
    private func refreshFolders(ofMoved item: Item?, error: Error?) {
        guard error == nil, let metadata = item?.metadata, dbManager?.isOrHoldsEvictableFile(metadata) == true else {
            return
        }

        uploadedFilesRefresh.itemMoved(ocId: metadata.ocId)
    }

    /// Let the folders above a file that was just uploaded offer "Remove Downloaded Items".
    private func refreshFolders(ofUploaded item: Item?, error: Error?) {
        guard error == nil, let metadata = item?.metadata, !metadata.directory, metadata.downloaded, !metadata.keepDownloaded else {
            return
        }

        uploadedFilesRefresh.fileUploaded(ocId: metadata.ocId)
    }

    public func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion _: NSFileProviderItemVersion,
        options _: NSFileProviderDeleteItemOptions = [],
        request _: NSFileProviderRequest,
        completionHandler: @Sendable @escaping (Error?) -> Void
    ) -> Progress {
        guard !blockSync else {
            logger.info("Not deleting item because synchronization is blocked.", [.item: identifier])
            completionHandler(NSFileProviderError(.serverUnreachable))

            return Progress()
        }

        let actionId = UUID()
        insertSyncAction(actionId)

        logger.debug("Received request to delete item.", [.item: identifier])

        guard let ncAccount else {
            logger.debug("Not deleting item because account is not set up yet.", [.item: identifier])
            endActionWaitingForSetup(actionId)
            completionHandler(NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let ignoredFiles else {
            logger.debug("Not deleting item because ignore list not received.", [.item: identifier])
            endActionWaitingForSetup(actionId)
            completionHandler(NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        guard let dbManager else {
            logger.debug("Not deleting item because database unavailable.", [.item: identifier])
            endActionWaitingForSetup(actionId)
            // Retried once the setup signals that `.notAuthenticated` is resolved, unlike `.cannotSynchronize`.
            completionHandler(NSFileProviderError(.notAuthenticated))
            return Progress()
        }

        let progress = Progress(totalUnitCount: 1)
        Task {
            let item: Item
            do {
                item = try await Item.resolveStoredItem(
                    identifier: identifier,
                    account: ncAccount,
                    remoteInterface: ncKit,
                    dbManager: dbManager,
                    unresolvedParentError: Self.unresolvedParentMutationError,
                    log: log
                )
            } catch {
                logger.error("Could not resolve the item for deletion.", [.item: identifier, .error: error])
                insertErrorAction(actionId)
                completionHandler(error)
                return
            }

            logger.debug("Found item for identifier.", [.item: identifier, .name: item.filename])
            let error = await item.delete(domain: domain, ignoredFiles: ignoredFiles, dbManager: dbManager)

            if error == nil, !item.isFolderModeLink {
                await BundleSync.noteFolderModeChange(at: item.metadata.remotePath(), account: ncAccount, remoteInterface: ncKit, dbManager: dbManager, log: log)
            }

            if let error {
                insertErrorAction(actionId)
                recordItemSyncError(
                    identifier: identifier,
                    relativePath: relativePath(of: item.metadata, account: ncAccount),
                    fileName: item.filename,
                    operation: .delete,
                    error: error
                )
                signalEnumerator(completionHandler: { _ in })
            } else {
                removeSyncAction(actionId)
                clearItemSyncError(identifier: identifier)
            }

            progress.completedUnitCount = 1
            logger.debug("Calling item deletion completion handler.", [.item: identifier, .name: item.filename, .error: error])
            completionHandler(error)
        }
        return progress
    }

    public func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request _: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        logger.debug("System requested enumerator.", [.item: containerItemIdentifier])

        // Refusing here is what stops remote changes arriving: the app discovers them and signals the working set, but the signal carries no data and reaches this extension as a request for an enumerator, so declining it declines both the push and the polling path.
        //
        // It has to be an error rather than an enumerator which reports nothing. An empty but successful enumeration tells the framework that the container is empty, which for a replicated extension is an instruction to delete every child of it from disk. Failing loses nothing; succeeding emptily loses the user's files.
        guard !blockSync else {
            logger.info("Not providing enumerator for item because synchronization is blocked.", [.item: containerItemIdentifier])
            throw NSFileProviderError(.serverUnreachable)
        }

        guard let ncAccount else {
            logger.debug("Not providing enumerator for item because account is not set up yet.", [.item: containerItemIdentifier])
            throw NSFileProviderError(.notAuthenticated)
        }

        guard let dbManager else {
            logger.debug("Not providing enumerator for item because database is unavailable.", [.item: containerItemIdentifier])
            // Retried once the setup signals that `.notAuthenticated` is resolved. After three `.cannotSynchronize`
            // the system stops asking for working-set changes for good, so no server change reaches Finder again.
            throw NSFileProviderError(.notAuthenticated)
        }

        return try Enumerator(
            enumeratedItemIdentifier: containerItemIdentifier,
            account: ncAccount,
            remoteInterface: ncKit,
            dbManager: dbManager,
            domain: domain,
            log: log
        )
    }

    ///
    /// The system's deadline for this call is about 3 minutes, but reconciling a large materialized set (hundreds of
    /// thousands of items) takes longer, so the system cancelled it ("took too long … killing it") and asked again at
    /// once: full reconciles ran back to back. So the system is answered at once and the reconcile runs in the
    /// background, one at a time; changes that arrive meanwhile are merged into one more run.
    ///
    public func materializedItemsDidChange(completionHandler: @escaping () -> Void) {
        completionHandler()
        materializedReconciler.request()
    }

    lazy var materializedReconciler = CoalescingRunner { [weak self] done in
        guard let self else {
            done()
            return
        }
        reconcileMaterializedItems(done: done)
    }

    private func reconcileMaterializedItems(done: @escaping @Sendable () -> Void) {
        guard let ncAccount else {
            logger.debug("Not purging stale local file metadatas because account not set up.")
            done()
            return
        }

        guard let dbManager else {
            logger.debug("Not purging stale local file metadatas because database is not available.")
            done()
            return
        }

        guard let manager else {
            logger.debug("Could not get file provider manager.")
            done()
            return
        }

        let materialisedEnumerator = manager.enumeratorForMaterializedItems()
        let materialisedObserver = MaterializedEnumerationObserver(account: ncAccount, dbManager: dbManager, log: log) { [weak self] materialized, evicted in
            // Covers eviction (files going dataless) and out-of-band
            // materialization the observer discovers itself. Downloads via
            // `Item.fetchContents` are handled there instead, because they update
            // the database before this enumeration runs (#10085).
            let changed = materialized.union(evicted)
            if let self, !changed.isEmpty {
                refreshRemoveDownloadVisibility(forAncestorsOfFileOcIds: Set(changed.map(\.rawValue)), manager: manager, dbManager: dbManager, logger: logger)
            }
            done()
        }
        materialisedObserver.enumerateItems(using: materialisedEnumerator)
    }

    // MARK: - Helper functions

    func signalEnumerator(completionHandler: @Sendable @escaping (_ error: Error?) -> Void) {
        guard let manager else {
            logger.error("Cannot get file provider manager for domain. Cannot signal enumerator.")
            return
        }

        manager.signalEnumerator(for: .workingSet, completionHandler: completionHandler)
    }

    ///
    /// Note that an upload starts inside the folder `parent`. If the system holds a bundle around it as a plain folder,
    /// the bundle is presented as uploading, see ``BundleUploadTracker``.
    ///
    /// - Returns: What to pass to ``endBundleUpload(_:succeeded:)``.
    ///
    private func beginBundleUpload(parent: NSFileProviderItemIdentifier, bytes: Int64, progress: Progress, account: Account, dbManager: FilesDatabaseManager) -> BundleUpload? {
        guard parent != .rootContainer, let parentPath = dbManager.itemMetadata(parent)?.remotePath() else {
            return nil
        }
        guard let ocId = BundleSync.folderModeAppIdentifier(of: parentPath, account: account, dbManager: dbManager) else {
            return nil
        }

        let token = BundleUploadTracker.shared.begin(ocId: ocId, bytes: bytes, progress: progress) { [weak self] in
            await self?.bytesToUpload(inBundle: ocId, dbManager: dbManager)
        } onChange: { [weak self] ocId in
            self?.presentAgain(ocIds: [ocId], dbManager: dbManager)
        }
        return BundleUpload(ocId: ocId, token: token)
    }

    private struct BundleUpload {
        let ocId: String
        let token: UUID
    }

    private func endBundleUpload(_ upload: BundleUpload?, succeeded: Bool) {
        if let upload {
            BundleUploadTracker.shared.end(ocId: upload.ocId, token: upload.token, succeeded: succeeded)
        }
    }

    private func bytesToUpload(inBundle ocId: String, dbManager: FilesDatabaseManager) async -> Int64? {
        guard let url = try? await manager?.getUserVisibleURL(for: NSFileProviderItemIdentifier(ocId)) else {
            logger.error("Could not find a bundle on disk to measure its upload.", [.item: ocId])
            return nil
        }

        let isScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let bytes = BundleSync.bytesToUpload(inBundleAt: url, ocId: ocId, dbManager: dbManager)
        logger.info("Measured the upload of a bundle: \(bytes.map(String.init) ?? "unknown") bytes left.", [.item: ocId])
        return bytes
    }

    ///
    /// Report items to the system again whose presentation changed although nothing changed on the server.
    ///
    private func presentAgain(ocIds: [String], dbManager: FilesDatabaseManager) {
        guard dbManager.markForReporting(ocIds: ocIds) else {
            return
        }
        signalEnumerator { [weak self] error in
            if let error {
                self?.logger.error("Could not report the upload state of a bundle.", [.error: error])
            }
        }
    }

    private func signalEnumeratorAfterAccountSetup() {
        guard let manager else {
            logger.error("Could not get manager for domain. Cannot signal enumerator after account setup.")
            return
        }

        assert(ncAccount != nil)

        manager.signalErrorResolved(NSFileProviderError(.notAuthenticated)) { error in
            if error != nil {
                self.logger.error("Cannot resolve .notAuthenticated error.", [.error: error?.localizedDescription])
            }
        }

        if let dbManager {
            _ = dbManager.markForReporting(ocIds: BundleUploadTracker.shared.takeLeftovers())
        }

        logger.debug("Signalling enumerators.")
        notifyChange()

        // Also nudge the root container so its enumerator's `enumerateChanges(for:from:)` is
        // invoked shortly after the extension starts. Best-effort: when no enumerator is
        // active for the root container at signal time, the framework debounces the signal
        // and the call is effectively a no-op. The reliable refresh of cached
        // `NSFileProviderItem` snapshots after an extension version bump happens via
        // ``refreshFrameworkCacheIfExtensionVersionChanged`` below; this signal just shortens
        // the path on launches where Finder is already actively viewing the root.
        manager.signalEnumerator(for: .rootContainer) { error in
            if error != nil {
                self.logger.error("Failed to signal root container enumerator after account setup.", [.error: error?.localizedDescription])
            }
        }

        refreshFrameworkCacheIfExtensionVersionChanged()
        refreshFoldersOfEarlierUploadsOnce()
    }

    /// Earlier versions did not refresh the folders above uploaded files, so those may still lack "Remove Downloaded Items".
    private func refreshFoldersOfEarlierUploadsOnce() {
        guard manager != nil, let dbManager, !config.refreshedFoldersOfEarlierUploads else {
            return
        }

        Task {
            let files = dbManager.evictableFileOcIds()
            var folders = Set<NSFileProviderItemIdentifier>()
            for start in stride(from: 0, to: files.count, by: 1000) {
                folders.formUnion(dbManager.ancestorContainerIdentifiers(ofFileItemsWithOcIds: Set(files[start ..< min(start + 1000, files.count)])))
            }

            logger.info("Refreshing \(folders.count) folder(s) above \(files.count) downloaded file(s) once.")
            for folder in folders {
                await refreshFolder(folder)
            }
            // Only now, so that an interrupted run starts over at the next launch.
            config.refreshedFoldersOfEarlierUploads = true
            logger.info("Refreshed the folders above downloaded files.")
        }
    }

    /// Ask the system to read a folder again, so it notices a changed "Remove Downloaded Items" state.
    private func refreshFolder(_ folder: NSFileProviderItemIdentifier) async {
        do {
            try await manager?.requestModification(of: [.lastUsedDate], forItemWithIdentifier: folder)
        } catch {
            logger.error("Could not refresh a folder above a downloaded file.", [.item: folder, .error: error.localizedDescription])
        }
    }

    ///
    /// On the first launch after the extension bundle's `CFBundleShortVersionString` changes, walk every non-deleted item in the database and call `NSFileProviderManager.requestModification(of: [.lastUsedDate], forItemWithIdentifier:)` for each.
    ///
    /// Each `requestModification` schedules a `modifyItem(…)` call from the framework into this extension. Our `modifyItem` builds a fresh ``Item`` from the database row and returns it via the completion handler — and the fresh `Item`'s ``Item/itemVersion`` carries a `metadataVersion` that embeds the current extension version (see ``Item/itemVersion``). The framework compares that against its cached `metadataVersion` (which was derived under the previous extension version), detects the mismatch, and writes the fresh snapshot — including the freshly computed `userInfo` keys, `contentPolicy`, `fileSystemFlags`, etc. — into its cache.
    ///
    /// Without this iteration, only items in the working set get their cached snapshots refreshed after a version bump (via the version-tagged sync anchor in ``Enumerator``). Placeholder children of containers Finder isn't actively enumerating — the bulk of items in a fresh sync — would otherwise keep their pre-upgrade snapshots until the user actively interacts with them. The same `requestModification(of: [.lastUsedDate], …)` nudge is used by ``Item/signalKeepDownloaded`` for individual keep-downloaded toggles.
    ///
    /// The current bundle version is persisted to ``FileProviderDomainDefaults/lastSeenExtensionVersion`` only after the iteration has finished issuing every nudge, so an interrupted launch redoes the work on the next start rather than skipping items.
    ///
    /// See nextcloud/desktop#10065.
    ///
    private func refreshFrameworkCacheIfExtensionVersionChanged() {
        guard let manager else {
            logger.error("Cannot refresh framework cache because the file provider manager is not available.")
            return
        }

        guard let dbManager else {
            logger.error("Cannot refresh framework cache because the database manager is not available.")
            return
        }

        guard let ncAccount else {
            logger.error("Cannot refresh framework cache because the account is not set up.")
            return
        }

        let bundle = Bundle(for: type(of: self))

        // Includes `Bundle.itemDerivationRevision`, so a build that changes how items are derived also refreshes them.
        guard let currentVersion = bundle.itemSnapshotVersion else {
            logger.error("Cannot refresh framework cache because the extension bundle has no CFBundleShortVersionString.")
            return
        }

        let lastSeenVersion = config.lastSeenExtensionVersion

        guard currentVersion != lastSeenVersion else {
            logger.debug("Extension version \"\(currentVersion)\" unchanged since last launch. Skipping framework cache refresh.")
            return
        }

        let items = dbManager
            .itemMetadatas(account: ncAccount.ncKitAccount)
            .filter { metadata in
                !metadata.deleted
                    && metadata.ocId != NSFileProviderItemIdentifier.rootContainer.rawValue
                    && metadata.ocId != NSFileProviderItemIdentifier.trashContainer.rawValue
            }

        logger.info("Extension version changed from \"\(lastSeenVersion ?? "<nil>")\" to \"\(currentVersion)\". Requesting metadata refresh for \(items.count) item(s).")

        // Fire-and-forget: each `requestModification` returns quickly after scheduling the
        // framework's modifyItem call. Sequential awaits keep the request-queue throughput
        // predictable and avoid spawning one Swift `Task` per database row (which for large
        // synced sets would be wasteful even if the system-level queue would coalesce them).
        Task { [weak self] in
            guard let self else {
                return
            }

            for metadata in items {
                let identifier = NSFileProviderItemIdentifier(metadata.ocId)

                do {
                    try await manager.requestModification(of: [.lastUsedDate], forItemWithIdentifier: identifier)
                } catch {
                    logger.error("Failed to request modification on item for framework cache refresh after extension version bump.", [.item: identifier, .error: error.localizedDescription])
                }
            }

            // Persist the new version once every nudge has been issued — even if some of
            // them errored. The next launch under the same version will skip this work; the
            // small subset of items that errored will refresh through normal user-interaction
            // paths (item(for:), explicit enumeration) once Finder touches them, because the
            // `metadataVersion` comparison still detects the mismatch on those paths.
            config.lastSeenExtensionVersion = currentVersion
            logger.info("Framework cache refresh completed after extension version bump.", [.account: ncAccount])
        }
    }

    ///
    /// Concurrent invocations of this method are serialized: at most one `performSetup(…)` runs
    /// at a time. Duplicate invocations — by value equality on ``Account`` — received while a
    /// setup is already in flight (tracked via ``pendingAccount``) or already completed (tracked
    /// via ``ncAccount``) are dropped silently. This prevents concurrent XPC callers from each
    /// opening their own NextcloudKit session and spinning up their own `FilesDatabaseManager`
    /// (and hence their own Realm) for the same credentials.
    ///
    /// - Parameters:
    ///     - completionHandler: An optional completion handler which will be provided an error, if any occurred. Omitting this completion handler is fine, but you won't get notified of errors.
    ///
    @objc func setupDomainAccount(
        user: String,
        userId: String,
        serverUrl: String,
        password: String,
        userAgent: String = "Nextcloud-macOS/FileProviderExt",
        completionHandler: (@Sendable (NSError?) -> Void)? = nil
    ) {
        let account = Account(user: user, id: userId, serverUrl: serverUrl, password: password)

        logger.info("Setting up domain account for user: \(user), userId: \(userId), serverUrl: \(serverUrl), password: \(password.isEmpty ? "<empty>" : "<not-empty>"), ncKitAccount: \(account.ncKitAccount)")

        guard password.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"password\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        guard serverUrl.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"serverUrl\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        guard user.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"user\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        guard userId.isEmpty == false else {
            logger.info("Cancelling domain account setup because \"userId\" is an empty string.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        setupLock.lock()

        if account == ncAccount || account == pendingAccount {
            setupLock.unlock()
            logger.info("Cancelling domain account setup because of receiving the same account information repeatedly.")
            completionHandler?(nil)
            return
        }

        pendingAccount = account
        let previous = setupChain
        let generation = setupGeneration

        let next = Task { [weak self] in
            _ = await previous.value

            guard let self else {
                return
            }

            await performSetup(account: account, generation: generation, userAgent: userAgent, completionHandler: completionHandler)
            clearPendingAccount(matching: account)
        }

        setupChain = next
        setupLock.unlock()
    }

    ///
    /// Synchronous cleanup helper used by the ``setupChain`` continuation so the lock acquisition
    /// stays out of the surrounding asynchronous context. `NSLock.lock()` / `unlock()` are
    /// unavailable from async functions in Swift 6 because awaiting across them can deadlock the
    /// cooperative thread pool; doing the lock dance inside this synchronous method sidesteps the
    /// diagnostic without changing the semantics.
    ///
    private func clearPendingAccount(matching account: Account) {
        setupLock.lock()

        if pendingAccount == account {
            pendingAccount = nil
        }

        setupLock.unlock()
    }

    ///
    /// Store the account for later access, unless ``removeAccount()`` superseded the setup started at `generation`.
    ///
    func storeAccount(_ account: Account, generation: Int) -> Bool {
        setupLock.lock()
        defer { setupLock.unlock() }

        guard generation == setupGeneration else {
            return false
        }

        config.serverUrl = account.serverUrl
        config.user = account.username
        config.userId = account.id
        keychain.savePassword(account.password, for: account.username)

        return true
    }

    ///
    /// Publish the authenticated account, unless ``removeAccount()`` superseded the setup started at `generation`.
    ///
    func publishAccount(_ account: Account, generation: Int) -> Bool {
        setupLock.lock()
        defer { setupLock.unlock() }

        guard generation == setupGeneration else {
            return false
        }

        ncAccount = account
        observeServerReachability(account: account)

        return true
    }

    ///
    /// Forget the account and delete its stored password, superseding every setup queued or running until now.
    ///
    /// - Returns: `true` if no password of the domain is left in the keychain.
    ///
    @discardableResult
    func removeAccount() -> Bool {
        setupLock.lock()
        defer { setupLock.unlock() }

        setupGeneration += 1
        pendingAccount = nil
        if let ncAccount {
            ServerReachability.shared.reset(account: ncAccount.ncKitAccount)
        }
        ncAccount = nil

        return keychain.deletePassword()
    }

    ///
    /// Runs the actual account setup work for one ``Account``.
    ///
    /// Must only be invoked from the ``setupChain`` serialization queue established by
    /// ``setupDomainAccount(user:userId:serverUrl:password:userAgent:completionHandler:)``.
    ///
    private func performSetup(
        account: Account,
        generation: Int,
        userAgent: String,
        completionHandler: (@Sendable (NSError?) -> Void)?
    ) async {
        // Store account information independently from the main app for later access.
        guard storeAccount(account, generation: generation) else {
            logger.info("Cancelling domain account setup because the account was removed meanwhile.")
            completionHandler?(NSError(.missingAccountInformation))
            return
        }

        ncKit.appendSession(account: account, userAgent: userAgent)

        var authAttemptState = AuthenticationAttemptResultState.connectionError // default

        // Retry a few times if we have a connection issue
        let options = NKRequestOptions(checkInterceptor: false)

        for authTimeout in AuthenticationTimeouts {
            authAttemptState = await ncKit.tryAuthenticationAttempt(account: account, options: options)

            guard authAttemptState == .connectionError else {
                break
            }

            logger.info("Authentication try timed out. Trying again soon.")
            try? await Task.sleep(nanoseconds: authTimeout)
        }

        switch authAttemptState {
            case .authenticationError:
                logger.error("Authentication failed due to bad credentials.")
                completionHandler?(NSError(.invalidCredentials))
                return
            case .connectionError:
                // Despite multiple connection attempts we are still getting connection issues.
                // Connection error should be provided
                logger.error("Authentication failed due to a connection error.")
                completionHandler?(NSError(.connection))
                return
            case .success:
                logger.info("Successfully authenticated.")
        }

        await MainActor.run {
            guard publishAccount(account, generation: generation) else {
                logger.info("Not publishing the authenticated account because it was removed meanwhile.")
                completionHandler?(NSError(.missingAccountInformation))
                return
            }

            let databaseManager = FilesDatabaseManager(
                account: account,
                fileProviderDomainIdentifier: domain.identifier,
                log: log
            )
            // TODO: Initial file creation does not persist item metadata until the upload succeeds.
            // If the extension restarts while that upload is still in progress, startup cleanup
            // cannot distinguish its chunks from an abandoned upload and may remove them.
            cleanupAbandonedChunkUploads(
                usingRemoteInterface: ncKit,
                dbManager: databaseManager,
                logger: logger
            )
            dbManager = databaseManager

            ncKit.setup(groupIdentifier: Bundle.main.bundleIdentifier!)
            signalAccountReady()
            completionHandler?(nil)
            signalEnumeratorAfterAccountSetup()
        }
    }

    ///
    /// The domain account, waiting up to `timeoutNanoseconds` for setup to publish it.
    ///
    /// - Throws: `NSFileProviderError(.notAuthenticated)` when no account arrives within
    ///   `timeoutNanoseconds`.
    ///
    func awaitAccount(timeoutNanoseconds: UInt64 = 10_000_000_000) async throws -> Account {
        if let ncAccount {
            return ncAccount
        }

        let token = UUID()

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            accountReadyLock.lock()
            accountReadyWaiters[token] = continuation
            accountReadyLock.unlock()

            // The account may have been published between the check above and the enqueue.
            if ncAccount != nil {
                resumeAccountWaiter(token)
                return
            }

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                self?.resumeAccountWaiter(token)
            }
        }

        // Read after the resume, not at the resume site: a timeout that races an account landing a
        // moment later should still hand back the account rather than fail the request.
        guard let account = ncAccount else {
            throw NSFileProviderError(.notAuthenticated)
        }

        return account
    }

    ///
    /// Resume one parked waiter, if it has not been resumed already.
    ///
    private func resumeAccountWaiter(_ token: UUID) {
        accountReadyLock.lock()
        let continuation = accountReadyWaiters.removeValue(forKey: token)
        accountReadyLock.unlock()
        continuation?.resume()
    }

    ///
    /// Release everything parked in ``awaitAccount(timeoutNanoseconds:)`` once setup has published
    /// ``ncAccount``.
    ///
    func signalAccountReady() {
        accountReadyLock.lock()
        let waiters = accountReadyWaiters
        accountReadyWaiters.removeAll()
        accountReadyLock.unlock()

        if !waiters.isEmpty {
            logger.debug("Account is set up; releasing \(waiters.count) waiting request(s).")
        }

        for continuation in waiters.values {
            continuation.resume()
        }
    }

    func updatedSyncStateReporting(oldActions: Set<UUID>) {
        actionsLock.lock()

        guard oldActions.isEmpty != syncActions.isEmpty else {
            logger.debug("Cancelling synchronization state report due to lack of state change.")
            actionsLock.unlock()
            return
        }

        var argument: String?

        if config.syncPaused {
            // Transfers cancelled by the pause still end here; the app keeps showing the pause.
            argument = "SYNC_PAUSED"
        } else if oldActions.isEmpty, !syncActions.isEmpty {
            argument = "SYNC_STARTED"
        } else if !oldActions.isEmpty, syncActions.isEmpty {
            argument = errorActions.isEmpty ? "SYNC_FINISHED" : "SYNC_FAILED"
            errorActions = []
        }

        actionsLock.unlock()

        guard let argument else {
            logger.error("State argument is nil.")
            return
        }

        logger.debug("Reporting synchronization state.", [.name: argument])

        app?.reportSyncStatus(argument, forDomainIdentifier: domain.identifier.rawValue)

        if argument == "SYNC_FINISHED" || argument == "SYNC_FAILED", pruneResolvedItemSyncErrors() {
            reportItemSyncErrors()
        }
    }

    /// Reports the extension's current synchronization state to the app unconditionally.
    ///
    /// Unlike ``updatedSyncStateReporting(oldActions:)``, which is edge-triggered and deliberately
    /// bails when sync activity has not changed, this always emits a report. The main app opens an
    /// XPC connection to the extension on launch; at that point it needs the current resting state
    /// — typically idle, i.e. "all good" — otherwise it falls back to the misleading
    /// "Some files could not be synced!" message. See
    /// https://github.com/nextcloud/desktop/issues/10053.
    func reportCurrentSyncState() {
        actionsLock.lock()
        let syncing = !syncActions.isEmpty
        let failed = !errorActions.isEmpty
        actionsLock.unlock()

        let argument = if config.syncPaused {
            "SYNC_PAUSED"
        } else if syncing {
            "SYNC_STARTED"
        } else if failed {
            "SYNC_FAILED"
        } else {
            "SYNC_FINISHED"
        }

        logger.debug("Reporting current synchronization state on request.", [.name: argument])

        app?.reportSyncStatus(argument, forDomainIdentifier: domain.identifier.rawValue)
        reportRemoteChangesStalled()
        reportServerUnreachable()
        reportItemSyncErrors()
        transfers.publishNow()
    }

    // MARK: Item sync errors

    ///
    /// Send the current list of failed items to the app.
    ///
    /// Every failed operation asks for this, and each report looks up all listed items in the database. Requests that arrive during a report are merged into
    /// one more report after it, so a burst of failures does not block a thread per failure.
    ///
    func reportItemSyncErrors() {
        itemSyncErrorsReport.request()
    }

    /// Created in `init`, because the first use of a lazy property is not thread-safe.
    lazy var itemSyncErrorsReport = CoalescingRunner { [weak self] done in
        defer { done() }

        guard let self else {
            return
        }

        _ = pruneResolvedItemSyncErrors()
        itemSyncErrors.publish { json, totalCount in
            app?.reportItemSyncErrors?(json, totalCount: totalCount, forDomainIdentifier: domain.identifier.rawValue)
        }
    }

    ///
    /// List an item in the app's activity view because an operation on it failed.
    ///
    func recordItemSyncError(identifier: NSFileProviderItemIdentifier, relativePath: String, fileName: String, operation: ItemSyncErrorReporter.Operation, error: Error, detail: String? = nil) {
        guard itemSyncErrors.record(identifier: identifier, relativePath: relativePath, fileName: fileName, operation: operation, error: error, detail: detail) else {
            return
        }

        logger.info("Reporting failed item to the app.", [.item: identifier, .name: fileName, .error: error])
        reportItemSyncErrors()
    }

    ///
    /// Forget failed creations whose item the server has by now.
    ///
    /// A failed creation is listed under the identifier the system gave the new item. When the upload reached the server although the call failed (for example
    /// when the extension did not answer in time), the system takes the item from the next listing under its server identifier and never asks to create it again,
    /// so ``clearItemSyncError(identifier:)`` is never called for it.
    ///
    /// - Returns: `true` when an entry was removed.
    ///
    func pruneResolvedItemSyncErrors() -> Bool {
        guard let dbManager, let ncAccount else {
            return false
        }

        let removed = itemSyncErrors.prune { entry in
            guard dbManager.itemMetadata(ocId: entry.identifier) == nil,
                  let metadata = dbManager.itemMetadata(account: ncAccount.ncKitAccount, locatedAtRemoteUrl: ncAccount.davFilesUrl + "/" + entry.relativePath)
            else {
                return false
            }

            return !metadata.deleted && !metadata.etag.isEmpty
        }

        if removed > 0 {
            logger.info("Removed failed creations the server has by now from the app's list.", [.name: String(removed)])
        }

        return removed > 0
    }

    ///
    /// Remove an item from the app's activity view after an operation on it succeeded.
    ///
    func clearItemSyncError(identifier: NSFileProviderItemIdentifier) {
        guard itemSyncErrors.clear(identifier: identifier) else {
            return
        }

        logger.info("Item no longer fails; updating the app.", [.item: identifier])
        reportItemSyncErrors()
    }

    ///
    /// Whether a known folder is no longer in the files of the account, e.g. because it was moved to the trash.
    ///
    private func isOutsideFiles(folder identifier: NSFileProviderItemIdentifier, account: Account, dbManager: FilesDatabaseManager) -> Bool {
        guard identifier != .rootContainer, let metadata = dbManager.directoryMetadata(ocId: identifier.rawValue) else {
            return false
        }

        return !metadata.remotePath().hasPrefix(account.davFilesUrl + "/")
    }

    ///
    /// Folders and packages are not listed as transfers: their progress counts files, not bytes.
    ///
    static func isDirectory(_ item: NSFileProviderItem) -> Bool {
        item.contentType?.conforms(to: .directory) == true
    }

    ///
    /// The path of a stored item relative to the domain root, as shown to the user.
    ///
    func relativePath(of metadata: SendableItemMetadata, account: Account) -> String {
        relativePath(forServerUrl: metadata.serverUrl, fileName: metadata.fileName, account: account)
    }

    ///
    /// The path of an item relative to the domain root, from its parent's identifier and its name.
    ///
    func relativePath(parent: NSFileProviderItemIdentifier, fileName: String, account: Account, dbManager: FilesDatabaseManager) -> String {
        guard parent != .rootContainer, let parentMetadata = dbManager.itemMetadata(parent) else {
            return fileName
        }

        let parentPath = relativePath(of: parentMetadata, account: account)
        return parentPath.isEmpty ? fileName : parentPath + "/" + fileName
    }

    private func relativePath(forServerUrl serverUrl: String, fileName: String, account: Account) -> String {
        var path = serverUrl.hasPrefix(account.davFilesUrl) ? String(serverUrl.dropFirst(account.davFilesUrl.count)) : serverUrl
        while path.hasPrefix("/") {
            path.removeFirst()
        }
        return path.isEmpty ? fileName : path + "/" + fileName
    }

    ///
    /// Tell the app whenever the extension's own requests stop reaching the server or reach it again.
    ///
    func observeServerReachability(account: Account) {
        ServerReachability.shared.observe(account: account.ncKitAccount) { [weak self] _ in
            self?.reportServerUnreachable()
        }
    }

    ///
    /// Tell the app whether the extension's requests currently reach the server, so it does not show "Syncing" while
    /// every request times out.
    ///
    func reportServerUnreachable() {
        guard let account = ncAccount else {
            return
        }

        let unreachable = ServerReachability.shared.isUnreachable(account: account.ncKitAccount)

        if unreachable {
            logger.error("Requests to the server keep failing to connect; reporting the server as unreachable.", [.domain: domain.identifier.rawValue])
        } else {
            logger.debug("Requests reach the server.", [.domain: domain.identifier.rawValue])
        }

        app?.reportServerUnreachable?(unreachable, forDomainIdentifier: domain.identifier.rawValue)
    }
}
