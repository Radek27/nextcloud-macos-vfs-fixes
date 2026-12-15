//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import RealmSwift

public extension FilesDatabaseManager {
    func set(keepDownloaded: Bool, for metadata: SendableItemMetadata) throws -> SendableItemMetadata? {
        guard let result = itemMetadatas.where({ $0.ocId == metadata.ocId }).first else {
            let error = "Did not update keepDownloaded for item metadata as it was not found."
            logger.error(error, [.item: metadata.ocId, .name: metadata.fileName])

            throw NSError(
                domain: Self.errorDomain,
                code: ErrorCode.metadataNotFound.rawValue,
                userInfo: [NSLocalizedDescriptionKey: error]
            )
        }

        try ncDatabase().write {
            result.keepDownloaded = keepDownloaded

            logger.debug("Updated keepDownloaded status for item metadata.", [.item: metadata.ocId, .name: metadata.fileName])
        }
        return SendableItemMetadata(value: result)
    }
}

extension FilesDatabaseManager {
    ///
    /// Set `keepDownloaded` on several rows in one write transaction, touching only rows whose value differs.
    /// Every commit walks the whole database file, so one write per descendant of a large folder is very slow.
    ///
    /// - Returns: The identifiers of the rows that exist, whether or not their value had to change. Missing rows are skipped.
    ///
    func set(keepDownloaded: Bool, forOcIds ocIds: [String]) throws -> Set<String> {
        let database = ncDatabase()
        var found = Set<String>()
        var toChange = [RealmItemMetadata]()

        for ocId in ocIds {
            guard let row = database.object(ofType: RealmItemMetadata.self, forPrimaryKey: ocId) else {
                logger.error("Did not update keepDownloaded for item metadata as it was not found.", [.item: ocId])
                continue
            }
            found.insert(ocId)
            if row.keepDownloaded != keepDownloaded {
                toChange.append(row)
            }
        }

        if !toChange.isEmpty {
            try database.write {
                for row in toChange {
                    row.keepDownloaded = keepDownloaded
                }
            }
            logger.debug("Updated keepDownloaded status for \(toChange.count) item metadatas.")
        }

        return found
    }
}
