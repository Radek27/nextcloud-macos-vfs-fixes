//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import NextcloudKit

extension Enumerator {
    static func isInTrash(_ serverUrl: String, account: Account) -> Bool {
        serverUrl == account.trashUrl || serverUrl.hasPrefix(account.trashUrl + "/")
    }

    ///
    /// Prepare the listing of a trashed folder for the database: leave out the bundle manifest, which only the server
    /// holds, and give each item the identifier the system already knows it by.
    ///
    /// The server lists trashed items under their bare file id. Stored as such, they would replace the rows with the
    /// original identifiers, and the system would see every item deleted and a new one in its place.
    ///
    static func filesOfTrashedFolder(_ files: [NKFile], serverUrl: String, account: Account, dbManager: FilesDatabaseManager) async -> [NKFile] {
        let rows = await dbManager.perform { $0.trashedItemMetadatas(account: account, inFolderAt: serverUrl) }
        var rowsById = [String: SendableItemMetadata]()
        var rowsByLocation = [String: SendableItemMetadata]()

        for row in rows {
            rowsByLocation[row.remotePath()] = row

            for id in Set([row.ocId, row.fileId]) where !id.isEmpty {
                // A row stored under a bare file id by an earlier listing gives way to the original one.
                if let other = rowsById[id], other.ocId != other.fileId { continue }
                rowsById[id] = row
            }
        }

        return files.compactMap { file in
            guard file.directory || file.fileName != BundleManifest.fileName else {
                return nil
            }

            let byId = [file.fileId, file.ocId].lazy.filter { !$0.isEmpty }.compactMap { rowsById[$0] }.first
            guard let row = byId ?? rowsByLocation[file.serverUrl + "/" + file.fileName] else {
                return file
            }

            var file = file
            file.ocId = row.ocId
            if file.fileId.isEmpty {
                file.fileId = row.fileId
            }
            // Restoring needs the original location, which only a listing of the trash itself tells.
            if file.trashbinOriginalLocation.isEmpty, !row.trashbinOriginalLocation.isEmpty {
                file.trashbinFileName = row.trashbinFileName
                file.trashbinOriginalLocation = row.trashbinOriginalLocation
                file.trashbinDeletionTime = row.trashbinDeletionTime
            }
            return file
        }
    }
}
