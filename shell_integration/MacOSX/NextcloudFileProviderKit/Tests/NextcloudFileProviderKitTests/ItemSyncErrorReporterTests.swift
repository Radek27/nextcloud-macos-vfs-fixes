//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import Testing

///
/// Coverage for the list of failed items the extension sends to the app.
///
@Suite("Reporting failed items")
struct ItemSyncErrorReporterTests {
    private static let cannotSynchronize = NSFileProviderError(.cannotSynchronize)

    private func decode(_ json: String) throws -> [ItemSyncErrorReporter.Entry] {
        try JSONDecoder().decode([ItemSyncErrorReporter.Entry].self, from: Data(json.utf8))
    }

    @Test("A failed item is listed and removed again after a success")
    func recordAndClear() throws {
        let reporter = ItemSyncErrorReporter()
        let identifier = NSFileProviderItemIdentifier("item")

        #expect(reporter.record(identifier: identifier, relativePath: "Documents/a.txt", fileName: "a.txt", operation: .createFile, error: Self.cannotSynchronize))

        let listed = try decode(reporter.snapshot().json)
        #expect(listed.count == 1)
        #expect(listed.first?.relativePath == "Documents/a.txt")
        #expect(listed.first?.fileName == "a.txt")
        #expect(listed.first?.reason.isEmpty == false)

        #expect(reporter.clear(identifier: identifier))
        #expect(try decode(reporter.snapshot().json).isEmpty)
        #expect(!reporter.clear(identifier: identifier))
    }

    @Test("The same failure again does not count as a change")
    func unchangedEntry() {
        let reporter = ItemSyncErrorReporter()
        let identifier = NSFileProviderItemIdentifier("item")

        #expect(reporter.record(identifier: identifier, relativePath: "a", fileName: "a", operation: .delete, error: Self.cannotSynchronize))
        #expect(!reporter.record(identifier: identifier, relativePath: "a", fileName: "a", operation: .delete, error: Self.cannotSynchronize))
        #expect(reporter.record(identifier: identifier, relativePath: "a", fileName: "a", operation: .modifyMetadata, error: Self.cannotSynchronize))
        #expect(reporter.snapshot().totalCount == 1)
    }

    @Test("Errors with their own report or an account-wide state are not listed", arguments: [
        NSFileProviderError.Code.excludedFromSync,
        .insufficientQuota,
        .serverUnreachable,
        .notAuthenticated,
        .noSuchItem
    ])
    func ignoredErrors(code: NSFileProviderError.Code) {
        let reporter = ItemSyncErrorReporter()
        #expect(!reporter.record(identifier: NSFileProviderItemIdentifier("item"), relativePath: "a", fileName: "a", operation: .createFile, error: NSFileProviderError(code)))
        #expect(reporter.snapshot().totalCount == 0)
    }

    @Test("The server's message is used when there is one")
    func detailIsUsed() throws {
        let reason = try #require(ItemSyncErrorReporter.reason(for: Self.cannotSynchronize, operation: .modifyContents, detail: "Forbidden"))
        #expect(reason.hasSuffix("Forbidden."))
    }

    @Test("A transient error keeps its message")
    func transientMessage() throws {
        let error = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [NSLocalizedDescriptionKey: "The file is locked"])
        let reason = try #require(ItemSyncErrorReporter.reason(for: error, operation: .modifyContents))
        #expect(reason.contains("The file is locked."))
    }

    @Test("The list sent to the app is capped but the count is not")
    func capped() throws {
        let reporter = ItemSyncErrorReporter()
        let total = ItemSyncErrorReporter.maximumReportedEntries + 5

        for index in 0 ..< total {
            _ = reporter.record(identifier: NSFileProviderItemIdentifier("item-\(index)"), relativePath: "\(index)", fileName: "\(index)", operation: .createFile, error: Self.cannotSynchronize)
        }

        let (json, totalCount) = reporter.snapshot()
        let listed = try decode(json)
        #expect(totalCount == total)
        #expect(listed.count == ItemSyncErrorReporter.maximumReportedEntries)
        #expect(listed.last?.identifier == "item-\(total - 1)")
    }
}
