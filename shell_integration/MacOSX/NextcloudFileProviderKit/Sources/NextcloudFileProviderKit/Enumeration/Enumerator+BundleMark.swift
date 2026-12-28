//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation
import NextcloudKit

extension Enumerator {
    ///
    /// Note which folders of a listing carry the ``BundleMark``, and mark the listed folder when it holds a bundle
    /// manifest but is not marked yet, as a bundle uploaded before the mark existed or copied on the server.
    ///
    /// - Parameters:
    ///   - serverUrl: The folder that was listed.
    ///   - files: The items of the listing.
    ///   - data: The raw listing reply, which holds the marks.
    ///
    static func recordBundleMarks(
        serverUrl: String,
        files: [NKFile],
        data: AFDataResponse<Data>,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        log: any FileProviderLogging
    ) async {
        guard BundleSync.isEnabled else {
            return
        }

        let logger = FileProviderLogger(category: "Enumerator", log: log)
        let directoryIds = Set(files.filter(\.directory).map(\.ocId))
        let marks = BundleMark.marks(in: data.data ?? Data()).filter { directoryIds.contains($0.key) }
        let markedIds = marks.filter(\.value).map(\.key)
        await dbManager.perform { $0.recordServerBundles(markedOcIds: markedIds) }

        let holdsManifest = files.contains { !$0.directory && $0.fileName == BundleManifest.fileName && $0.serverUrl == serverUrl }
        let folderName = (serverUrl as NSString).lastPathComponent
        guard holdsManifest, !BundleSync.isFolderModeAppName(folderName) else {
            return
        }

        // Only a listing that shows the folder itself tells whether it is marked already.
        guard let folderId = files.first(where: { $0.directory && $0.serverUrl + "/" + $0.fileName == serverUrl })?.ocId,
              marks[folderId] != true
        else {
            return
        }

        let error = await remoteInterface.markAsBundle(remotePath: serverUrl, account: account, options: .init())
        guard error == .success else {
            logger.error("Could not mark a bundle folder on the server.", [.error: error, .url: serverUrl])
            return
        }
        // The system keeps the type it holds the folder with here; other devices meet the folder as a package.
        logger.info("Marked a bundle folder on the server.", [.url: serverUrl])
        await dbManager.perform { $0.recordServerBundles(markedOcIds: [folderId]) }
    }
}
