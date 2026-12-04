//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// The items chosen with "Copy on Server", waiting for "Paste Here on Server".
///
/// Kept in the extension's user defaults so it survives the extension being stopped between the two actions. One
/// clipboard for all accounts, like the system clipboard; it remembers its account so a paste into another account is
/// refused (a server-side copy cannot cross accounts).
///
public struct ServerCopyClipboard: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// Used to find the item again if it was moved or renamed after it was copied.
        public var ocId: String
        public var remotePath: String
        public var fileName: String
        public var directory: Bool
    }

    public var domainIdentifier: String
    public var entries: [Entry]

    static let defaultsKey = "NextcloudFileProviderKit.serverCopyClipboard"

    func save(to defaults: UserDefaults) throws {
        try defaults.set(JSONEncoder().encode(self), forKey: Self.defaultsKey)
    }

    static func load(from defaults: UserDefaults) -> ServerCopyClipboard? {
        guard let data = defaults.data(forKey: defaultsKey) else {
            return nil
        }

        return try? JSONDecoder().decode(ServerCopyClipboard.self, from: data)
    }

    ///
    /// The copy requests for pasting into the folder at `destinationServerUrl`, using each item's current location.
    ///
    func requests(pastingInto destinationServerUrl: String, dbManager: FilesDatabaseManager) -> [ServerCopy.Request] {
        entries.map { entry in
            let source = if let metadata = dbManager.itemMetadata(ocId: entry.ocId), !metadata.deleted, !metadata.isTrashed {
                ServerCopy.Source(metadata: metadata)
            } else {
                ServerCopy.Source(remotePath: entry.remotePath, fileName: entry.fileName, directory: entry.directory)
            }

            return ServerCopy.Request(source: source, destinationServerUrl: destinationServerUrl)
        }
    }
}
