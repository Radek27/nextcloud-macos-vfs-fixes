//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import RealmSwift

///
/// A bundle this device is creating, or created, on the server.
///
/// A folder already known at a new bundle's server path is another item, so the creation is refused as a name
/// collision. A retry of a creation that got partway, though, may find the folder it made itself, and the system may
/// also ask again to create a bundle whose creation already completed: this record tells these apart from a copy. It
/// is kept after the creation completes for that reason. See ``Item`` `createBundle`.
///
final class RealmPendingBundleCreate: Object {
    /// The identifier the system gave the new bundle.
    @Persisted(primaryKey: true) var itemIdentifier = ""
    /// The server path the bundle is created at, in composed Unicode form.
    @Persisted var remotePath = ""

    convenience init(itemIdentifier: String, remotePath: String) {
        self.init()
        self.itemIdentifier = itemIdentifier
        self.remotePath = remotePath
    }
}
