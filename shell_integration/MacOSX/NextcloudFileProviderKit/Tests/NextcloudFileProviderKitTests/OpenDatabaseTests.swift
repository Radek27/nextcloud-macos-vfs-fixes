//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@testable import NextcloudFileProviderKit
import RealmSwift
import XCTest

final class OpenDatabaseTests: NextcloudFileProviderKitTestCase {
    /// A database in memory is gone once nothing has it open.
    func testDatabaseStaysOpenBetweenAccesses() throws {
        let configuration = Realm.Configuration(inMemoryIdentifier: name, objectTypes: [RealmServerBundle.self])

        func write() throws {
            try autoreleasepool {
                let realm = try Realm(configuration: configuration)
                try realm.write { realm.add(RealmServerBundle(ocId: "bundle")) }
            }
        }
        func count() throws -> Int {
            try autoreleasepool { try Realm(configuration: configuration).objects(RealmServerBundle.self).count }
        }

        try write()
        XCTAssertEqual(try count(), 0, "Without it, every access opens the database again")

        let open = try OpenDatabase(configuration: configuration)
        try write()
        XCTAssertEqual(try count(), 1)
        withExtendedLifetime(open) {}
    }
}
