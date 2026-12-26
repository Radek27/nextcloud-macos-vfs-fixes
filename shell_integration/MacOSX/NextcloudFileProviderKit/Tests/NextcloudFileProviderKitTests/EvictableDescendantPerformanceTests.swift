//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import RealmSwift
@testable import TestInterface
import XCTest

/// `hasEvictableDescendantFile` runs for every folder item the system reads (item version and
/// user info). The `downloaded` index halves its cost on large databases (5.4 → 2.5 s for 1,000
/// checks over 101k rows, measured 2026-12-16).
final class EvictableDescendantPerformanceTests: XCTestCase {
    static let account = Account(user: "perf", id: "perf", serverUrl: "https://cloud.example.com", password: "x")

    func testFolderChecksStayFastOnLargeDatabase() throws {
        Realm.Configuration.defaultConfiguration.inMemoryIdentifier = name
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EvictablePerf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let dbManager = FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier("perf"),
            log: FileProviderLogMock()
        )
        let root = Self.account.davFilesUrl
        let realm = dbManager.ncDatabase()
        try realm.write {
            for folder in 0 ..< 300 {
                let directory = RealmItemMetadata()
                directory.ocId = "dir-\(folder)"
                directory.account = Self.account.ncKitAccount
                directory.directory = true
                directory.updateLocation(serverUrl: root, fileName: "folder\(folder)")
                realm.add(directory)
                for file in 0 ..< 100 {
                    let item = RealmItemMetadata()
                    item.ocId = "file-\(folder)-\(file)"
                    item.account = Self.account.ncKitAccount
                    item.downloaded = folder < 10 // only the first 10 folders hold downloads
                    item.updateLocation(serverUrl: root + "/folder\(folder)", fileName: "f\(file).txt")
                    realm.add(item)
                }
            }
        }

        let folders = (0 ..< 300).compactMap { dbManager.itemMetadata(ocId: "dir-\($0)") }
        let start = ContinuousClock.now
        var withDownloads = 0
        for folder in folders where dbManager.hasEvictableDescendantFile(directoryMetadata: folder) {
            withDownloads += 1
        }
        let elapsed = ContinuousClock.now - start
        print("hasEvictableDescendantFile x300 on 30k rows: \(elapsed)")

        XCTAssertEqual(withDownloads, 10)
        XCTAssertLessThan(elapsed, .seconds(5)) // guards only against pathological regressions
    }
}
