//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

extension BundleSync {
    ///
    /// The bytes of the files in the bundle at `url` which are not on the server yet: those the database does not know as
    /// uploaded with the same size. Only reads file attributes.
    ///
    /// - Returns: `nil` if the bundle cannot be read or is not in the database.
    ///
    static func bytesToUpload(inBundleAt url: URL, ocId: String, dbManager: FilesDatabaseManager) -> Int64? {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        guard (try? url.checkResourceIsReachable()) == true,
              let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [.producesRelativePathURLs])
        else {
            return nil
        }

        var sizes = [String: Int64]()
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else {
                continue
            }
            if values.isDirectory == true {
                // Listing a folder that is not downloaded would make the system ask us for it. All in it is on the server.
                if isDataless(file) {
                    enumerator.skipDescendants()
                }
            } else if values.isRegularFile == true {
                sizes[file.relativePath.precomposedStringWithCanonicalMapping] = Int64(values.fileSize ?? 0)
            }
        }

        // After the files, so that one finished in the meantime is not counted.
        guard let bundle = dbManager.itemMetadata(ocId: ocId) else {
            return nil
        }
        let prefix = bundle.remotePath() + "/"
        for item in dbManager.childItems(directoryMetadata: bundle) where item.uploaded && !item.directory && !item.deleted {
            let path = String(item.remotePath().dropFirst(prefix.count)).precomposedStringWithCanonicalMapping
            if sizes[path] == item.size {
                sizes[path] = nil
            }
        }
        return sizes.values.reduce(0, +)
    }

    private static func isDataless(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }
}
