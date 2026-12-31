//  SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation

///
/// Working-set change derivation. Because a change notification only ever signals `.workingSet`,
/// this is the path that drives remote changes into the framework for items the system tracks
/// (visited folders and downloaded files) and the subtrees they reach.
///
extension Enumerator {
    ///
    /// Derive and report the working-set changes since `date`.
    ///
    /// Combines the changes discovered by scanning the materialised items directly against the
    /// server (``scanMaterialisedItemsForRemoteChanges()``) with the pending local changes
    /// re-derived from the database (``FilesDatabaseManager/pendingWorkingSetChanges(since:)``). The
    /// server scan is what surfaces remote changes the database-only reconstruction misses:
    /// non-materialised items, and items whose own parent directory did not itself change.
    ///
    func enumerateWorkingSetChanges(
        for observer: NSFileProviderChangeObserver, since date: Date, anchor: NSFileProviderSyncAnchor
    ) {
        logger.debug("Enumerating changes in working set.", [.account: account])

        let anchorKey = String(data: anchor.rawValue, encoding: .utf8) ?? ""

        Task {
            // Derive the change set once per drain sequence. The scan is destructive — it persists its
            // discoveries to the database as it recurses — so on the framework's moreComing
            // re-invocations we must drain the buffer rather than re-derive, or every change beyond the
            // first batch is silently dropped.
            if !changeBuffer.isPrimed(forKey: anchorKey) {
                // A re-invocation under a *different* anchor is a fresh enumeration; drop any stale
                // remainder before deriving anew.
                changeBuffer.reset()
                logger.debug("Working-set change buffer not primed for anchor \(anchorKey); deriving changes.", [.account: account])
                let scope = dbManager.workingSetSignals.scanStarted()

                let serverChanges = await scanMaterialisedItemsForRemoteChanges(scope: scope)

                // A server that changes folders whenever they are read makes a scan find only folders with a new
                // ETag. Anything else is a real change, and further pushes about these folders must not wait.
                if serverChanges.updated.contains(where: { !$0.directory }) || !serverChanges.deleted.isEmpty {
                    dbManager.workingSetSignals.scanFoundFileChanges()
                }
                let pendingLocalChanges = dbManager.pendingWorkingSetChanges(since: date)

                let changes = ChangeSet(
                    mergingUpdated: [serverChanges.updated, pendingLocalChanges.updated],
                    deleted: [serverChanges.deleted, pendingLocalChanges.deleted]
                )

                // Sort created+updated by remote-path length (ascending) so parent directories are
                // reported before their children. Draining the single combined list front-to-back
                // preserves this across batches; without it macOS may create a rename-destination folder
                // to house a child before it processes the parent rename, briefly leaving both the old
                // and new folder names on disk.
                // Paths of equal length are ordered by path, so the order does not depend on which scan read finished first.
                let sortedUpdated = changes.createdAndUpdated
                    .sorted { ($0.remotePath().count, $0.remotePath()) < ($1.remotePath().count, $1.remotePath()) }

                let finalAnchor = serverChanges.hadFailure ? anchor : currentAnchor
                changeBuffer.prime(
                    key: anchorKey,
                    finalAnchorRawValue: finalAnchor.rawValue,
                    updated: sortedUpdated,
                    deleted: changes.deleted,
                    incomplete: serverChanges.hadFailure
                )
            }

            // Intermediate batches use continuation anchors. If the scan was incomplete, keep the
            // incoming anchor for the final batch so missed changes are retried on the next signal.
            let finalAnchor = changeBuffer.isPrimedIncomplete() ? anchor : currentAnchor
            let moreComing = drainChangeBuffer(
                for: observer,
                finalAnchor: finalAnchor,
                suggested: observer.suggestedBatchSize
            )

            if !moreComing, dbManager.workingSetSignals.scanFinished() {
                signalWorkingSetAgain(unlessScanStartedSince: dbManager.workingSetSignals.scanCount)
            }
        }
    }

    ///
    /// How long to wait after handing over the final batch before signalling again, so the system has finished
    /// that enumeration and does not drop the new signal as well.
    ///
    static let workingSetResignalDelay: Duration = .seconds(5)

    ///
    /// Signal the working set once more because a change notification arrived during the scan whose changes were
    /// just delivered. The system may drop a signal for an enumeration already in progress, and then the announced
    /// change would stay invisible until an unrelated notification arrives.
    ///
    /// - Parameter scanCount: The ``WorkingSetSignalTracker/scanCount`` when the scan ended. The system often answers the
    ///   notification itself with another scan right away, and signalling then would only cause one more scan.
    ///
    func signalWorkingSetAgain(unlessScanStartedSince scanCount: Int) {
        logger.info("A change notification arrived during the working-set scan; signalling the working set again.", [.account: account])

        guard let domain else {
            return
        }

        Task { [logger, dbManager] in
            try? await Task.sleep(for: Self.workingSetResignalDelay)

            guard dbManager.workingSetSignals.scanCount == scanCount else {
                logger.info("The system already started another working-set scan; not signalling again.")
                return
            }

            guard let manager = NSFileProviderManager(for: domain) else {
                logger.error("Could not get the file provider manager to signal the working set again.")
                return
            }

            do {
                try await manager.signalEnumerator(for: .workingSet)
            } catch {
                logger.error("Could not signal the working set again.", [.error: error])
            }
        }
    }

    ///
    /// Scan the materialised items (and any changed subtrees they reveal) on the server, persist the
    /// discovered changes to the database, and return them.
    ///
    /// The returned changes are reported to the working-set change observer directly. Relying on
    /// ``FilesDatabaseManager/pendingWorkingSetChanges(since:)`` alone to re-derive the report from
    /// the database loses changes to non-materialised items and to items in subtrees whose own parent
    /// directory did not change, because that reconstruction is gated on the materialised set and
    /// `syncTime`.
    ///
    /// - Returns: The discovered creations and updates (combined into `updated`) and the items that
    ///   were marked deleted.
    ///
    func scanMaterialisedItemsForRemoteChanges(scope: WorkingSetSignalTracker.ScanScope = .everything) async -> (
        updated: [SendableItemMetadata], deleted: [SendableItemMetadata], hadFailure: Bool
    ) {
        logger.debug("Checking materialised items for changes on the server...")

        defer {
            logger.debug("Completed checking materialised items for changes on the server.")
        }

        // Trashed rows are excluded because trashing moves `serverUrl` to the trashbin without
        // setting `deleted`, and the ordinary DAV path 404s there — which the scan reads as a
        // deletion of the row trash reconciliation needs.
        // Unlike when enumerating items we can't progressively enumerate items as we need to
        // wait to see which items are truly deleted and which have just been moved elsewhere.
        // Visited folders and downloaded files. Sort in terms of their remote URLs.
        // This way we ensure we visit parent folders before their children.
        // The system never lists what is inside a package, so rows in there (left over from when it was a plain
        // folder) are not part of its working set: reading them only reports items the system does not know.
        var packages = PresentedPackages(dbManager: dbManager, homeUrl: account.davFilesUrl)

        // The length of a path is computed once per item, as comparing whole paths takes seconds in a large account.
        let materialisedItems = dbManager
            .materialisedItemMetadatas(account: account.ncKitAccount)
            .filter { !$0.deleted && !$0.isTrashed && !packages.containsOrIs(folderUrl: $0.serverUrl) }
            .map { (item: $0, pathLength: $0.remotePath().utf8.count) }
            .sorted { $0.pathLength < $1.pathLength }
            .map(\.item)

        /// Those of `items` the system can know. The marks are read again, as reading folders during the scan adds some.
        func outsidePackages(_ items: [SendableItemMetadata]) -> [SendableItemMetadata] {
            guard !items.isEmpty else { return [] }
            var packages = PresentedPackages(dbManager: dbManager, homeUrl: account.davFilesUrl)
            return items.filter { !packages.containsOrIs(folderUrl: $0.serverUrl) }
        }

        var accumulatedCreations = [SendableItemMetadata]()
        var accumulatedUpdates = [SendableItemMetadata]()
        var accumulatedDeletions = [SendableItemMetadata]()
        var scannedItemIds = Set<String>()
        // Track read failures so one unreadable folder no longer aborts the whole scan (see the
        // read-error branch below). `hadReadFailure` is returned to the caller so it can avoid
        // advancing the working-set sync point past changes this pass could not discover.
        var hadReadFailure = false
        var failedItemIds = Set<String>()

        // Work queue seeded with the materialised items. A changed child directory discovered while
        // scanning is appended ONLY when its subtree actually contains a materialised item, so its
        // changed descendants are visited too — otherwise a depth-1 read of a visited folder surfaces
        // the changed subdirectory but never the changed items inside it. A changed subdirectory whose
        // subtree holds nothing materialised is NOT enqueued: nothing inside it is part of the working
        // set, so there is nothing to keep in sync, and its contents are read lazily when the user
        // navigates into it. Without that bound a single working-set signal on a sparse / freshly
        // activated domain triggers a full recursive PROPFIND of every changed branch down to its
        // leaves (every never-enumerated descendant looks "new"), hammering the server. Unchanged
        // subtrees are likewise never enqueued, so the "skip unchanged directories" optimisation holds.
        // Lookups prepared once per scan. Searching every materialised item for each listed subfolder made the scan
        // of a large account bound by that search instead of by the server.
        let materialisedItemsByOcId = Dictionary(materialisedItems.map { ($0.ocId, $0) }, uniquingKeysWith: { first, _ in first })
        var materialisedOcIdsByPath = [String: Set<String>]()
        var materialisedOcIdsBelowPath = [String: Set<String>]()

        for item in materialisedItems {
            let path = item.remotePath().precomposedStringWithCanonicalMapping
            materialisedOcIdsByPath[path, default: []].insert(item.ocId)

            var end = path.endIndex
            while let slash = path[..<end].lastIndex(of: "/") {
                materialisedOcIdsBelowPath[String(path[..<slash]), default: []].insert(item.ocId)
                end = slash
            }
        }

        /// Whether a materialised item other than `ocId` is below `path`, or at it when `includingPath` is set.
        func hasOtherMaterialisedItem(below path: String, excluding ocId: String, includingPath: Bool) -> Bool {
            let path = path.precomposedStringWithCanonicalMapping

            if includingPath, materialisedOcIdsByPath[path]?.contains(where: { $0 != ocId }) == true {
                return true
            }

            return materialisedOcIdsBelowPath[path]?.contains(where: { $0 != ocId }) == true
        }

        // The server has no symbolic links of bundles, only their manifest, so asking for one returns 404. They are
        // listed with their folder.
        var itemsToScan = materialisedItems.filter { $0.symlinkTarget == nil }
        var scansEverything = true

        // Change notifications which named their folders only require those folders to be read. Changes elsewhere
        // are found by the next scan of everything, which the system or a notification without folders starts.
        if case let .folders(folderIds) = scope {
            let namedFolders = materialisedItems.filter { $0.directory && folderIds.contains($0.ocId) }

            if namedFolders.isEmpty {
                logger.info("None of the folders named by change notifications is materialised; checking all materialised items instead.")
            } else {
                logger.info("Checking only the folders named by change notifications for changes on the server.", [.account: account])
                itemsToScan = namedFolders
                scansEverything = false
            }
        }

        // A folder whose ETag is the one it had when an earlier scan checked everything below it has nothing changed
        // below it, so its materialised descendants are not read. Once in a while every folder is read, because lock
        // changes leave ETags alone.
        let scanMemory = dbManager.workingSetScanMemory
        let skipsUnchangedFolders = scanMemory.maySkipUnchangedFolders()
        let verifiedEtags = skipsUnchangedFolders ? scanMemory.verifiedEtags : [:]
        var verifiedThisScan = [String: String]()
        var verifiedPaths = [String: String]()
        var failedPaths = [String]()
        var readFolderCount = 0
        var skippedFolderCount = 0

        // Reads are issued in waves by remote-path depth, so a directory's read is merged before the deeper items it
        // covers are read.
        func remotePathDepth(_ metadata: SendableItemMetadata) -> Int {
            metadata.remotePath().count(where: { $0 == "/" })
        }

        var scanQueue = Dictionary(grouping: itemsToScan, by: remotePathDepth)
        var enqueuedDirectoryIds = Set(itemsToScan.filter(\.directory).map(\.ocId))

        // Folders to read even if they are unchanged, because an item in them is marked deleted.
        let pathsWithDeletedItems = dbManager.pathsOfFoldersWithDeletedItems(account: account.ncKitAccount)

        /// Queue `folder` for reading if items below it are marked deleted and the system knows its contents.
        /// - Returns: Whether items below it are marked deleted.
        func enqueueIfHoldingDeletedItems(_ folder: SendableItemMetadata) -> Bool {
            guard pathsWithDeletedItems.contains(folder.remotePath().precomposedStringWithCanonicalMapping) else {
                return false
            }

            if let row = dbManager.itemMetadata(ocId: folder.ocId), !row.deleted, row.visitedDirectory,
               enqueuedDirectoryIds.insert(folder.ocId).inserted
            {
                scanQueue[remotePathDepth(folder), default: []].append(folder)
            }
            return true
        }

        // Items a successful read listed, which exist on the server whatever their own read at an older path returned.
        var listedOcIds = Set<String>()

        // Items missing at the path they were read at. The paths are from the start of the scan, so an item or a folder
        // above it may have been moved or renamed since.
        var notFoundItems = [SendableItemMetadata]()

        /// Decide what the 404s collected so far mean: queue items which have another location by now to be read
        /// there, and take the others for deleted.
        func resolveNotFoundItems() {
            // Before looking up the rows: a move finished by now has its new location in the database.
            let runningMoveSources = dbManager.itemMoveActivity.runningSourcePaths

            for item in notFoundItems where !listedOcIds.contains(item.ocId) {
                let path = item.remotePath()

                if runningMoveSources.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                    logger.info("Item not found on the server is being moved; checking it in the next scan.", [.item: item.ocId, .url: path])
                    hadReadFailure = true
                    failedItemIds.insert(item.ocId)
                    failedPaths.append(path.precomposedStringWithCanonicalMapping)
                    continue
                }

                guard let current = dbManager.itemMetadata(ocId: item.ocId), !current.deleted, current.remotePath() != path else {
                    accumulatedDeletions.append(item)
                    continue
                }

                // Like at the start of the scan, neither trashed items nor the contents of packages are read.
                guard !current.isTrashed, !dbManager.isPresentedPackageOrInsideOne(folderUrl: current.serverUrl, homeUrl: account.davFilesUrl) else { continue }

                logger.info("Item not found on the server was moved during the scan; checking its new location.", [.item: item.ocId, .url: current.remotePath()])
                scannedItemIds.remove(item.ocId)
                scanQueue[remotePathDepth(current), default: []].append(current)
            }

            notFoundItems.removeAll()
        }

        while true {
            if scanQueue.isEmpty {
                resolveNotFoundItems()
            }

            guard let waveDepth = scanQueue.keys.min() else { break }

            let wave = scanQueue.removeValue(forKey: waveDepth) ?? []

            let toRead = wave.filter { candidate in
                guard !scannedItemIds.contains(candidate.ocId) else { return false }
                guard isLockFileName(candidate.fileName) == false else {
                    // Skip server requests for locally created lock files.
                    // They are not synchronised to the server for real.
                    // Thus they can be expected not to be found there.
                    // That would also cause their local deletion due to synchronisation logic.
                    logger.debug("Skipping materialised item in working set check because the name hints a lock file.", [.item: candidate, .name: candidate.name])
                    return false
                }
                return true
            }

            guard !toRead.isEmpty else { continue }

            await concurrentlyReadForWorkingSetScan(toRead) { itemToScan, readResult in
                // A sibling merged earlier in this wave covers this item when the server moved it into that sibling or onto its path.
                guard !scannedItemIds.contains(itemToScan.ocId) else { return }

                let itemRemoteUrl = itemToScan.remotePath()
                let changes = readResult.changes ?? ChangeSet()

                if readResult.error?.errorCode == 404 {
                    notFoundItems.append(itemToScan)
                    scannedItemIds.insert(itemToScan.ocId)
                    // Children are not marked deleted here — they may have moved with their parent.
                    logger.debug("Parent returned 404; children will be checked individually.", [.url: itemRemoteUrl])
                } else if let readError = readResult.error, readError != .success {
                    // A single unreadable folder must NOT abort discovery for the rest of the working set.
                    // The queue is sorted parent-first, so the account root and top-level folders (e.g. a
                    // very large "Talk" whose depth-1 PROPFIND times out) are scanned first; a `break` here
                    // meant one early failure silently stalled ALL remote-change propagation for every other
                    // folder — the "files uploaded on the web never appear" bug. Skip only the failing item
                    // (it is retried on the next scan) and keep scanning the remainder.
                    // See nextcloud/desktop#10442.
                    logger.error(
                        "Read of materialised item failed during working-set scan; skipping it and continuing with the rest of the working set.",
                        [.error: readError, .url: itemRemoteUrl]
                    )
                    hadReadFailure = true
                    failedItemIds.insert(itemToScan.ocId)
                    failedPaths.append(itemRemoteUrl.precomposedStringWithCanonicalMapping)
                    scannedItemIds.insert(itemToScan.ocId)
                    return
                } else {
                    accumulatedDeletions += outsidePackages(changes.deleted)
                    accumulatedUpdates += outsidePackages(changes.updated)
                    accumulatedCreations += outsidePackages(changes.created)

                    // Reading a directory's children does not by itself require scanning each child's own
                    // children. Track which children this read has already accounted for.
                    var childrenCoveredByThisRead = Set<String>()

                    if let readItems = readResult.metadatas, let readTarget = readItems.first {
                        listedOcIds.formUnion(readItems.map(\.ocId))
                        scannedItemIds.insert(readTarget.ocId)

                        if readTarget.directory {
                            verifiedThisScan[readTarget.ocId] = readTarget.etag
                            verifiedPaths[readTarget.ocId] = readTarget.remotePath().precomposedStringWithCanonicalMapping
                            readFolderCount += 1
                        }

                        if readItems.count > 1 {
                            childrenCoveredByThisRead.formUnion(readItems[1...].filter { !$0.directory }.map(\.ocId))
                        }

                        if readItems.count > 1 {
                            let childDirectories = readItems[1...].filter(\.directory)
                            let changedChildOcIds = Set(changes.updated.map(\.ocId))
                                .union(changes.created.map(\.ocId))

                            for childDirectory in childDirectories {
                                let holdsDeletedItems = enqueueIfHoldingDeletedItems(childDirectory)

                                // A changed child directory is scanned so its changed descendants are
                                // discovered, even when the directory itself is not materialised — but
                                // only when the working set actually tracks something inside it, i.e. it
                                // has a materialised descendant (a visited subfolder or a downloaded file).
                                // A changed-but-unmaterialised subtree is never crawled here: nothing in
                                // it is cached locally, so its contents are read lazily on navigation
                                // rather than walked now (which on a sparse domain would recurse into
                                // entire never-visited subtrees). Its own change is still reported above
                                // via `accumulatedUpdates` / `accumulatedCreations`.
                                if changedChildOcIds.contains(childDirectory.ocId) {
                                    let childPath = childDirectory.remotePath()
                                    let childHasMaterialisedDescendant = hasOtherMaterialisedItem(
                                        below: childPath, excluding: childDirectory.ocId, includingPath: true
                                    )
                                    if childHasMaterialisedDescendant,
                                       enqueuedDirectoryIds.insert(childDirectory.ocId).inserted
                                    {
                                        scanQueue[remotePathDepth(childDirectory), default: []].append(childDirectory)
                                    }
                                    continue
                                }

                                // Unchanged since an earlier scan checked everything below it: so is all below it.
                                if !holdsDeletedItems, let verifiedEtag = verifiedEtags[childDirectory.ocId], verifiedEtag == childDirectory.etag {
                                    let childPath = childDirectory.remotePath().precomposedStringWithCanonicalMapping
                                    childrenCoveredByThisRead.insert(childDirectory.ocId)
                                    childrenCoveredByThisRead.formUnion(materialisedOcIdsBelowPath[childPath] ?? [])
                                    verifiedThisScan[childDirectory.ocId] = verifiedEtag
                                    skippedFolderCount += 1
                                    continue
                                }

                                // Only skip unchanged child directories with no materialised descendants.
                                // Lock changes don't propagate etags, so dirs with visible children must be enumerated.
                                guard !holdsDeletedItems, let localItem = materialisedItemsByOcId[childDirectory.ocId],
                                      localItem.isInSameDatabaseStoreableRemoteState(childDirectory)
                                else {
                                    continue
                                }

                                let hasMaterialisedDescendants = hasOtherMaterialisedItem(
                                    below: localItem.remotePath(), excluding: localItem.ocId, includingPath: false
                                )

                                if !hasMaterialisedDescendants {
                                    childrenCoveredByThisRead.insert(childDirectory.ocId)
                                }
                            }
                        }

                        childrenCoveredByThisRead.formUnion(changes.deleted.map(\.ocId))
                    }

                    scannedItemIds.formUnion(childrenCoveredByThisRead)
                }
            }
        }

        // Catches moves across directories: items found at a new location (updated or new)
        // should not be marked deleted at the old location.
        let survivingOcIds = Set(accumulatedUpdates.map(\.ocId))
            .union(accumulatedCreations.map(\.ocId))
            .union(listedOcIds)

        accumulatedDeletions.removeAll { survivingOcIds.contains($0.ocId) }

        var reportedDeletions = [SendableItemMetadata]()
        var reportedDeletionIds = Set<String>()
        for deletedMetadata in accumulatedDeletions where !reportedDeletionIds.contains(deletedMetadata.ocId) {
            if deletedMetadata.status >= Status.inUpload.rawValue {
                logger.info("Skipping deletion of item with pending upload.", [.item: deletedMetadata.ocId])
                continue
            }

            // The system removes a deleted folder only once it is empty, and asks for each item it still holds in
            // there. Items below must be gone too, or the folder stays on the device and is never reported again.
            if deletedMetadata.directory {
                let deletedBelow = outsidePackages(dbManager.deleteDirectoryAndSubdirectoriesMetadata(ocId: deletedMetadata.ocId, keeping: survivingOcIds) ?? [])
                    .filter { $0.ocId != deletedMetadata.ocId && reportedDeletionIds.insert($0.ocId).inserted }

                reportedDeletions += deletedBelow.map { metadata in
                    var deleteMarked = metadata
                    deleteMarked.deleted = true
                    return deleteMarked
                }
            }

            var deleteMarked = deletedMetadata
            deleteMarked.deleted = true
            deleteMarked.syncTime = Date()
            dbManager.addItemMetadata(deleteMarked)
            reportedDeletions.append(deleteMarked)
            reportedDeletionIds.insert(deleteMarked.ocId)
        }

        // Deduplicate the discovered new/updated metadata by ocId, preserving order.
        var seenUpdatedOcIds = Set<String>()
        let discoveredUpdates = (accumulatedCreations + accumulatedUpdates).filter {
            seenUpdatedOcIds.insert($0.ocId).inserted
        }

        if discoveredUpdates.isEmpty, reportedDeletions.isEmpty {
            logger.info("No remote changes found in materialised items.")
        }

        logger.info(
            "Working-set scan read folders and skipped unchanged ones.",
            [.account: account, .readCount: readFolderCount, .skippedCount: skippedFolderCount]
        )

        // A folder counts as checked only when everything below it was read.
        if !failedPaths.isEmpty {
            verifiedThisScan = verifiedThisScan.filter { ocId, _ in
                guard let path = verifiedPaths[ocId] else {
                    return true
                }

                return !failedPaths.contains { $0 == path || $0.hasPrefix(path + "/") }
            }
        }

        scanMemory.recordCompletedScan(
            verified: verifiedThisScan,
            forgotten: Set(reportedDeletions.map(\.ocId)),
            wasFullScan: scansEverything && !skipsUnchangedFolders
        )

        if hadReadFailure {
            logger.error(
                "Working-set remote-change scan was incomplete: \(failedItemIds.count) item(s) could not be read and were skipped; their changes will be retried on the next scan. Not advancing the working-set sync point past the undiscovered changes.",
                [.account: account]
            )
        }

        return (updated: discoveredUpdates, deleted: reportedDeletions, hadFailure: hadReadFailure)
    }

    ///
    /// Read `items` from the server, handing each result to `merge` as it arrives.
    ///
    /// At most ``ItemJobActivity/idleScanConcurrency`` reads are in flight, or ``ItemJobActivity/busyScanConcurrency``
    /// while items are uploaded, downloaded, changed or deleted, so a scan does not hold those up.
    ///
    private func concurrentlyReadForWorkingSetScan(
        _ items: [SendableItemMetadata],
        merge: (SendableItemMetadata, RemoteReadResult) -> Void
    ) async {
        await withTaskGroup(of: (SendableItemMetadata, RemoteReadResult).self) { group in
            var inFlight = 0

            for item in items {
                while inFlight >= dbManager.itemJobActivity.scanConcurrency, let (readItem, result) = await group.next() {
                    inFlight -= 1
                    merge(readItem, result)
                }

                inFlight += 1

                // A package is read alone: the system never lists what is inside it.
                let readsChildren = item.directory && !BundleSync.isPresentedAsPackage(
                    folderNamed: item.fileName,
                    isAppHeldAsPackage: { self.dbManager.isAppHeldAsPackage(ocId: item.ocId) },
                    isServerBundle: { self.dbManager.isServerBundle(ocId: item.ocId) },
                    isHeldAsPlainFolder: { self.dbManager.isPackageHeldAsPlainFolder(ocId: item.ocId) }
                )

                group.addTask {
                    let result = await Enumerator.readServerUrl(
                        item.remotePath(),
                        account: self.account,
                        sourceMetadata: item,
                        remoteInterface: self.remoteInterface,
                        dbManager: self.dbManager,
                        depth: readsChildren ? .targetAndDirectChildren : .target,
                        log: self.logger.log
                    )
                    return (item, result)
                }
            }

            for await (readItem, result) in group {
                merge(readItem, result)
            }
        }
    }
}
