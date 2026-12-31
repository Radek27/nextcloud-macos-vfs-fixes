//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import RealmSwift

///
/// A folder with the name of a package which the system holds as a plain folder, because it sent the folder without
/// contents and then each item inside it. It must keep being presented as a folder, or the system refuses the item.
///
/// The record is kept apart from the item metadata, which listings of the server rewrite.
///
final class RealmPlainFolderPackage: Object {
    /// The item identifier of the folder.
    @Persisted(primaryKey: true) var ocId = ""

    convenience init(ocId: String) {
        self.init()
        self.ocId = ocId
    }
}
