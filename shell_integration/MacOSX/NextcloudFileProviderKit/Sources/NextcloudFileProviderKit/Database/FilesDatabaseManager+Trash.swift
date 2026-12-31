//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import RealmSwift

extension FilesDatabaseManager {
    func trashedItemMetadatas(account: Account) -> [SendableItemMetadata] {
        ncDatabase()
            .objects(RealmItemMetadata.self)
            .where { item in
                item.account == account.ncKitAccount &&
                    RealmItemMetadata.hasServerUrl(item, equalTo: account.trashUrl, includingDescendants: true)
            }
            .toUnmanagedResults()
    }

    /// The live row of the trashed folder at `folderUrl` and those of everything in it.
    func trashedItemMetadatas(account: Account, inFolderAt folderUrl: String) -> [SendableItemMetadata] {
        let metadatas = itemMetadatas
        let contents = metadatas
            .where { item in
                item.account == account.ncKitAccount && !item.deleted &&
                    RealmItemMetadata.hasServerUrl(item, equalTo: folderUrl, includingDescendants: true)
            }
            .toUnmanagedResults()

        guard let folder = itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: folderUrl, in: metadatas), !folder.deleted else {
            return contents
        }

        return [folder] + contents
    }

    ///
    /// Store the contents of a folder again below the folder's new location in the trash.
    ///
    /// A scan running while a folder is trashed can take the folder for deleted, and the rows of its contents are then removed with it.
    /// Without them the contents get new parents, and the system moves them out of the folder, right into the trash.
    ///
    /// - Parameters:
    ///   - contents: The rows of everything in the folder, read before it was trashed.
    ///   - oldFolderUrl: Where the folder was then.
    ///   - newFolderUrl: Where the folder is now.
    ///
    func restoreContents(_ contents: [SendableItemMetadata], ofFolderMovedFrom oldFolderUrl: String, to newFolderUrl: String) {
        guard !contents.isEmpty else {
            return
        }

        let database = ncDatabase()

        do {
            try database.write {
                for var metadata in contents where metadata.serverUrl.hasPrefix(oldFolderUrl) {
                    metadata.serverUrl = newFolderUrl + metadata.serverUrl.dropFirst(oldFolderUrl.count)

                    if let row = database.object(ofType: RealmItemMetadata.self, forPrimaryKey: metadata.ocId), !row.deleted {
                        let isMovedElsewhere = !row.isTrashed && !row.isDescendant(of: oldFolderUrl)
                        if isMovedElsewhere || row.hasSameRemotePath(as: metadata.remotePath()) {
                            continue
                        }
                    }

                    metadata.lockToken = nil
                    evictLogicalDuplicates(of: metadata, in: database)
                    database.add(RealmItemMetadata(value: metadata), update: .all)
                }
            }
        } catch {
            logger.error("Could not restore the contents of a trashed folder.", [.error: error, .url: newFolderUrl])
        }
    }
}
