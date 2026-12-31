//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// Tells which folders the system holds as packages or inside of packages, for many folders in a row.
///
/// Looking up a folder and all folders above it in the database, for every folder of a large account, took most of the
/// time of a working-set scan. So every folder is decided only once, and the database is asked only about folders at the
/// location of one which was marked, as the marks are the only thing it knows about them.
///
/// The marks are read on creation, so use a new one for every pass.
///
struct PresentedPackages {
    private let dbManager: FilesDatabaseManager
    private let homeUrl: String
    private let markedUrls: Set<String>
    private var known = [String: Bool]()

    /// - Parameter homeUrl: The address of the account root.
    init(dbManager: FilesDatabaseManager, homeUrl: String) {
        self.dbManager = dbManager
        self.homeUrl = homeUrl
        markedUrls = dbManager.urlsOfFoldersWithPackageMarks()
    }

    ///
    /// Whether the folder at `folderUrl`, or one of its ancestors below the account root, is held by the system as a
    /// package (see ``BundleSync/isPresentedAsPackage(folderNamed:isAppHeldAsPackage:isServerBundle:isHeldAsPlainFolder:)``).
    /// Rows below such a folder are left over from when it was a plain folder: the system knows none of them.
    ///
    mutating func containsOrIs(folderUrl: String) -> Bool {
        var undecided = [String]()
        var url = folderUrl
        var isInside = false

        while url.utf8.count > homeUrl.utf8.count, url.hasPrefix(homeUrl + "/"), let slash = url.lastIndex(of: "/") {
            if let decided = known[url] {
                isInside = decided
                break
            }
            undecided.append(url)
            url = String(url[..<slash])
        }

        // From the top down, as everything below a package is inside it.
        for url in undecided.reversed() {
            isInside = isInside || isPackage(url)
            known[url] = isInside
        }

        return isInside
    }

    private func isPackage(_ url: String) -> Bool {
        let ocId = markedUrls.contains(url) ? dbManager.itemMetadata(account: "", locatedAtRemoteUrl: url)?.ocId : nil

        return BundleSync.isPresentedAsPackage(
            folderNamed: String(url[(url.lastIndex(of: "/").map(url.index(after:)) ?? url.startIndex)...]),
            isAppHeldAsPackage: { ocId.map(dbManager.isAppHeldAsPackage(ocId:)) ?? false },
            isServerBundle: { ocId.map(dbManager.isServerBundle(ocId:)) ?? false },
            isHeldAsPlainFolder: { ocId.map(dbManager.isPackageHeldAsPlainFolder(ocId:)) ?? false }
        )
    }
}

extension FilesDatabaseManager {
    ///
    /// The addresses of the folders marked in ``RealmPackageModeApp``, ``RealmServerBundle`` or ``RealmPlainFolderPackage``.
    ///
    func urlsOfFoldersWithPackageMarks() -> Set<String> {
        let database = ncDatabase()
        let ocIds = Array(database.objects(RealmPackageModeApp.self).map(\.ocId))
            + Array(database.objects(RealmServerBundle.self).map(\.ocId))
            + Array(database.objects(RealmPlainFolderPackage.self).map(\.ocId))

        return Set(ocIds.compactMap { database.object(ofType: RealmItemMetadata.self, forPrimaryKey: $0)?.remotePath() })
    }
}
