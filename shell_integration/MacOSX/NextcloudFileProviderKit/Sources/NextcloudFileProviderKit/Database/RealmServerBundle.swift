//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import RealmSwift

///
/// A server folder that carries the ``BundleMark``: a bundle, presented as a package whatever its extension.
///
/// The record is made only when the system meets the folder as a package: when a listing first shows it marked, or
/// when the system sent it whole. It is never lifted, as the system refuses to change the type of an item it holds.
/// The record is kept apart from the item metadata, which listings of the server rewrite.
///
final class RealmServerBundle: Object {
    /// The item identifier of the folder.
    @Persisted(primaryKey: true) var ocId = ""

    convenience init(ocId: String) {
        self.init()
        self.ocId = ocId
    }
}
