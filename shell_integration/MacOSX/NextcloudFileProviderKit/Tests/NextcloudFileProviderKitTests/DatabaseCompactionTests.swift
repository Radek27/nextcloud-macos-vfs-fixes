//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import RealmSwift
import Testing

///
/// Guards the compaction of a database that is mostly empty space, which otherwise makes every write commit slow.
///
@Suite("Database compaction on launch", .serialized)
struct DatabaseCompactionTests {
    @Test func compactsOnlyLargeMostlyEmptyFiles() {
        let mb = 1024 * 1024
        #expect(FilesDatabaseManager.shouldCompact(totalBytes: 300 * mb, usedBytes: 40 * mb))
        #expect(!FilesDatabaseManager.shouldCompact(totalBytes: 300 * mb, usedBytes: 220 * mb))
        #expect(!FilesDatabaseManager.shouldCompact(totalBytes: 20 * mb, usedBytes: 1 * mb))
        // Large account: more than half used, but 152 MB of slack.
        #expect(FilesDatabaseManager.shouldCompact(totalBytes: 337 * mb, usedBytes: 185 * mb))
        #expect(!FilesDatabaseManager.shouldCompact(totalBytes: 250 * mb, usedBytes: 180 * mb))
    }

    @Test func reopeningShrinksMostlyEmptyFile() throws {
        let account = Account(user: UUID().uuidString, id: "compact", serverUrl: "https://compact.invalid", password: "password")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let domain = NSFileProviderDomainIdentifier(rawValue: UUID().uuidString)
        let fileURL = directory.appendingPathComponent(domain.rawValue).appendingPathExtension("realm")

        // Other suites replace the process-wide default configuration concurrently, so pin this test's file explicitly
        // while keeping the production settings (including shouldCompactOnLaunch) that the manager installed.
        var configuration = Realm.Configuration.defaultConfiguration
        autoreleasepool {
            _ = FilesDatabaseManager(account: account, databaseDirectory: directory, fileProviderDomainIdentifier: domain, log: FileProviderLogMock())
            configuration = Realm.Configuration.defaultConfiguration
            configuration.fileURL = fileURL
            let realm = try! Realm(configuration: configuration)
            let padding = String(repeating: "x", count: 4096)
            for batch in 0 ..< 20 {
                try! realm.write {
                    for index in 0 ..< 1000 {
                        let metadata = RealmItemMetadata()
                        metadata.ocId = "\(batch)-\(index)"
                        metadata.account = account.ncKitAccount
                        metadata.fileName = padding
                        realm.add(metadata)
                    }
                }
            }
            try! realm.write { realm.delete(realm.objects(RealmItemMetadata.self)) }
            realm.invalidate()
        }
        let before = try #require(try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int)
        #expect(before > FilesDatabaseManager.compactionMinimumFileSize)

        autoreleasepool {
            _ = try! Realm(configuration: configuration)
        }
        let after = try #require(try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int)
        #expect(after < before / 2)
    }
}
