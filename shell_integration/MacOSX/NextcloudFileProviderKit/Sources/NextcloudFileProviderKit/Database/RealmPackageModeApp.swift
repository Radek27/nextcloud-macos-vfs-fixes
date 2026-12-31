//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import RealmSwift

///
/// An app the system holds as a package rather than as a plain folder, because it reached this device whole (see
/// ``BundleSync``), or because an older build presented it as one, which shows when the system asks for its contents. It
/// must keep being presented as a package, or the system refuses the item.
///
/// The record is kept apart from the item metadata, which listings of the server rewrite.
///
final class RealmPackageModeApp: Object {
    /// The item identifier of the app.
    @Persisted(primaryKey: true) var ocId = ""

    convenience init(ocId: String) {
        self.init()
        self.ocId = ocId
    }
}
