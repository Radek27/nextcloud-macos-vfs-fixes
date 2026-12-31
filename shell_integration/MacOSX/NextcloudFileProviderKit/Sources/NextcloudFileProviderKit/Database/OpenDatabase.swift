//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import RealmSwift

///
/// Keeps the database open as long as this object lives.
///
/// Realm closes a database with its last instance. The next access then opens the file again, which reads the schema and
/// commits a write to the disk: about 25 ms instead of a few microseconds, for every property of an item that needs a lookup.
///
final class OpenDatabase: @unchecked Sendable {
    /// Only accessed on ``queue``, which it is confined to.
    private var realm: Realm?
    private let queue = DispatchQueue(label: "com.nextcloud.desktopclient.fileprovider.open-database")

    init(configuration: Realm.Configuration) throws {
        try queue.sync {
            let realm = try Realm(configuration: configuration, queue: queue)
            // Stay at no version of the data, or the file could not reuse the space of any later one.
            realm.autorefresh = false
            realm.invalidate()
            self.realm = realm
        }
    }
}
