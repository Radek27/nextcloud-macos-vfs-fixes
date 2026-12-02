//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

///
/// Guards for the properties of ``FilesDatabaseManager/perform(_:)`` that let the working-set scan read concurrently.
///
@Suite("Database calls off the cooperative pool", .serialized)
struct DatabasePerformTests {
    private func makeManager() throws -> (FilesDatabaseManager, URL) {
        let account = Account(user: UUID().uuidString, id: "perform", serverUrl: "https://perform.invalid", password: "password")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manager = FilesDatabaseManager(
            account: account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier(UUID().uuidString),
            log: FileProviderLogMock()
        )
        return (manager, directory)
    }

    /// Each body signals and then waits for the other, so a queue that ran them one after the other makes whichever runs first time out, in either start order.
    @Test func concurrentCallersAreNotSerialised() async throws {
        let (manager, directory) = try makeManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstStarted = DispatchSemaphore(value: 0)
        let secondStarted = DispatchSemaphore(value: 0)

        async let firstSawSecond = manager.perform { _ in
            firstStarted.signal()
            return secondStarted.wait(timeout: .now() + 5) == .success
        }
        async let secondSawFirst = manager.perform { _ in
            secondStarted.signal()
            return firstStarted.wait(timeout: .now() + 5) == .success
        }

        let (first, second) = await (firstSawSecond, secondSawFirst)

        #expect(first && second, "Callers must not be serialised by the hop; Realm already serialises writes.")
    }

    /// Concurrent hops rely on Realm to serialise writes, so none of them may be lost.
    @Test func concurrentWritesAreAllPersisted() async throws {
        let (manager, directory) = try makeManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = manager.account
        let ocIds = (0 ..< 64).map { "concurrent-\($0)" }

        await withTaskGroup(of: Void.self) { group in
            for ocId in ocIds {
                group.addTask {
                    await manager.perform { manager in
                        manager.addItemMetadata(SendableItemMetadata(ocId: ocId, fileName: "\(ocId).txt", account: account))
                    }
                }
            }
        }

        let stored = await manager.perform { manager in
            ocIds.filter { manager.itemMetadata(ocId: $0) != nil }.count
        }

        #expect(stored == ocIds.count, "Every concurrent write must be persisted.")
    }
}
