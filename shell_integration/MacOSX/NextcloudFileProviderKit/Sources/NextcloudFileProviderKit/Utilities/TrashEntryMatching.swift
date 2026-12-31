//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import NextcloudKit

///
/// Tells which local item an item listed in the server's trash is.
///
/// The server may answer the bare numeric file id as the `oc:id` of trashed items and leave `oc:fileid` out, while the
/// database keeps the full identifier an item had before it was trashed. Missing identifiers never match each other.
///
enum TrashEntryMatching {
    static func isSame(remoteOcId: String, remoteFileId: String, localOcId: String, localFileId: String) -> Bool {
        let remote = Set([remoteOcId, remoteFileId]).subtracting([""])
        return remote.contains(localOcId) || remote.contains(localFileId)
    }

    static func isSame(_ entry: NKTrash, _ metadata: SendableItemMetadata) -> Bool {
        isSame(remoteOcId: entry.ocId, remoteFileId: entry.fileId, localOcId: metadata.ocId, localFileId: metadata.fileId)
    }

    ///
    /// The part of a location inside a trashed folder that names the folder in the trash, and what follows it.
    ///
    /// - Returns: `nil` when `serverUrl` is not inside a trashed folder. Items directly in the trash are not.
    ///
    static func topLevelEntry(ofServerUrl serverUrl: String, account: Account) -> (name: String, rest: String)? {
        let prefix = account.trashUrl + "/"
        guard serverUrl.hasPrefix(prefix) else {
            return nil
        }

        let relative = serverUrl.dropFirst(prefix.count)
        guard let slash = relative.firstIndex(of: "/") else {
            return relative.isEmpty ? nil : (String(relative), "")
        }

        return (String(relative[..<slash]), String(relative[slash...]))
    }
}
