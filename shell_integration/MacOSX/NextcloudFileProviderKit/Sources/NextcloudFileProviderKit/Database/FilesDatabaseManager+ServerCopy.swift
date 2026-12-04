//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import RealmSwift

///
/// Database lookups for the server-side copy actions (``ServerCopy``).
///
extension FilesDatabaseManager {
    ///
    /// The names of the known items directly inside the folder at `serverUrl`, compared the way the Mac compares file
    /// names: Unicode-normalised and case-insensitive.
    ///
    /// The server allows `Report.txt` next to `report.txt`, but a Mac folder cannot show both, so a copy must not take a
    /// name that differs from an existing one only in case.
    ///
    func serverCopyTakenNames(inServerUrl serverUrl: String) -> Set<String> {
        let children = itemMetadatas.where { item in
            RealmItemMetadata.hasServerUrl(item, equalTo: serverUrl, includingDescendants: false) && !item.deleted
        }

        return Set(children.map { ServerCopy.comparableName($0.fileName) })
    }

    ///
    /// The `ocId` of the folder at `remotePath` when the system has listed it (it is visible in Finder), so new items in it
    /// must be reported. `nil` for unknown or never listed folders, which the system reads fresh when they are opened.
    ///
    func serverCopyVisitedFolderOcId(atRemotePath remotePath: String, account: Account) -> String? {
        if remotePath == account.davFilesUrl {
            return rootItemMetadata(account: account).flatMap { $0.visitedDirectory ? $0.ocId : nil }
        }

        guard let separator = remotePath.lastIndex(of: "/") else {
            return nil
        }

        let parentServerUrl = String(remotePath[..<separator])
        let name = String(remotePath[remotePath.index(after: separator)...]).precomposedStringWithCanonicalMapping
        let candidates = itemMetadatas.where { item in
            RealmItemMetadata.hasServerUrl(item, equalTo: parentServerUrl, includingDescendants: false)
                && item.directory && item.visitedDirectory && !item.deleted
        }

        return candidates.first { $0.fileName.precomposedStringWithCanonicalMapping == name }?.ocId
    }
}
