//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
import NextcloudKit

///
/// Items inside an app synced in folder mode, see ``BundleSync``.
///
extension Item {
    var isFolderModeLink: Bool {
        metadata.symlinkTarget != nil
    }

    ///
    /// Rename, move or retarget a link inside an app. Only the database and, a few seconds later, the app's manifest
    /// change; links are never uploaded. A link cannot leave its app.
    ///
    func modifyFolderModeLink(itemTarget: NSFileProviderItem, changedFields: NSFileProviderItemFields, dbManager: FilesDatabaseManager) async -> (Item?, Error?) {
        var updated = metadata
        var parentItemIdentifier = parentItemIdentifier

        if changedFields.contains(.parentItemIdentifier) {
            parentItemIdentifier = itemTarget.parentItemIdentifier
            if parentItemIdentifier == .rootContainer {
                updated.serverUrl = account.davFilesUrl
            } else if let parent = dbManager.directoryMetadata(ocId: parentItemIdentifier.rawValue) {
                updated.serverUrl = parent.remotePath()
            } else {
                logger.error("Not moving a link inside an app: the new folder is unknown.", [.item: itemIdentifier, .name: filename])
                return (nil, NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
            }
        }
        if changedFields.contains(.filename) {
            updated.fileName = itemTarget.filename
            updated.fileNameView = itemTarget.filename
        }
        if changedFields.contains(.contents), let target = itemTarget.symlinkTargetPath ?? nil {
            updated.symlinkTarget = target
            updated.etag = BundleSync.linkEtag(target: target)
        }
        if changedFields.contains(.contentModificationDate), let date = itemTarget.contentModificationDate ?? nil {
            updated.date = date
        }

        let oldPath = metadata.remotePath()
        let newPath = updated.remotePath()
        guard let appRoot = BundleSync.folderModeAppRoot(of: oldPath, account: account, dbManager: dbManager), appRoot == BundleSync.folderModeAppRoot(of: newPath, account: account, dbManager: dbManager), appRoot != newPath else {
            logger.error("Not moving a link out of its app: links exist only inside apps.", [.item: itemIdentifier, .name: filename])
            return (nil, NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
        }

        if updated != metadata {
            updated.uploaded = false
            dbManager.addItemMetadata(updated)
            await BundleSync.noteFolderModeChange(at: newPath, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: logger.log)
        }

        let item = await Item(
            metadata: updated,
            parentItemIdentifier: parentItemIdentifier,
            account: account,
            remoteInterface: remoteInterface,
            dbManager: dbManager,
            displayFileActions: false,
            remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
            log: logger.log
        )
        return (item, nil)
    }

    ///
    /// Delete a link inside an app: its row is marked deleted, so the manifest written a few seconds later drops it.
    ///
    func deleteFolderModeLink(dbManager: FilesDatabaseManager) async -> Error? {
        // Before marking the row: a listing in between would find the link in the manifest and bring it back.
        await BundleSync.noteFolderModeChange(at: metadata.remotePath(), account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: logger.log)

        guard dbManager.deleteItemMetadata(ocId: metadata.ocId) else {
            return NSFileProviderError(.cannotSynchronize)
        }
        return nil
    }

    ///
    /// After a file or folder inside an app changed: keep its executable bit and have the manifests of the apps it
    /// left and entered written again.
    ///
    /// - Parameters:
    ///   - previous: The item before the change.
    ///   - itemTarget: The item as the system describes it after the change.
    /// - Returns: The item to hand back to the system, with the executable bit it has on disk.
    ///
    static func completeFolderModeChange(previous: SendableItemMetadata, modified: Item, itemTarget: NSFileProviderItem, changedFields: NSFileProviderItemFields, dbManager: FilesDatabaseManager) async -> Item {
        var result = modified
        let account = modified.account
        let remoteInterface = modified.remoteInterface
        let log = modified.logger.log

        if !modified.metadata.directory, !modified.isFolderModeLink {
            // Only a change of the flags themselves may take the bit away: with new contents the system can
            // describe an executable file without it.
            let flags = itemTarget.fileSystemFlags ?? nil
            let isExecutable = if changedFields.contains(.fileSystemFlags), let flags {
                flags.contains(.userExecutable)
            } else {
                previous.isExecutable || (changedFields.contains(.contents) && flags?.contains(.userExecutable) == true)
            }
            if previous.isExecutable, flags?.contains(.userExecutable) != true {
                modified.logger.info("The system describes an executable file as not executable. Changed fields: \(changedFields.rawValue), executable from now on: \(isExecutable).", [.item: modified.itemIdentifier, .name: modified.filename])
            }
            if var stored = dbManager.itemMetadata(ocId: modified.metadata.ocId), stored.isExecutable != isExecutable {
                stored.isExecutable = isExecutable
                dbManager.addItemMetadata(stored)
                result = await Item(
                    metadata: stored,
                    parentItemIdentifier: modified.parentItemIdentifier,
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    displayFileActions: modified.displayFileActions,
                    remoteSupportsTrash: remoteInterface.supportsTrash(account: account),
                    log: log,
                    shouldFetchContent: modified.shouldFetchContent
                )
            }
        }

        let oldPath = previous.remotePath()
        let newPath = result.metadata.remotePath()
        await BundleSync.noteFolderModeChange(at: oldPath, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log)
        if BundleSync.folderModeAppRoot(of: newPath, account: account, dbManager: dbManager) != BundleSync.folderModeAppRoot(of: oldPath, account: account, dbManager: dbManager) {
            await BundleSync.noteFolderModeChange(at: newPath, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log)
        }
        return result
    }
}
