//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import Testing

///
/// Coverage for the list of running transfers the extension sends to the app.
///
@Suite("Reporting running transfers")
struct TransferReporterTests {
    /// Short enough to keep the tests fast, long enough to tell throttled sends apart.
    private static let interval: TimeInterval = 0.2
    /// How long a test waits for a send before it fails.
    private static let timeout: TimeInterval = 5

    ///
    /// Collects what the reporter sends.
    ///
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var lists = [[TransferReporter.Entry]]()
        private var times = [Date]()

        func append(_ json: String) {
            let list = (try? JSONDecoder().decode([TransferReporter.Entry].self, from: Data(json.utf8))) ?? []
            lock.lock()
            lists.append(list)
            times.append(Date())
            lock.unlock()
        }

        var all: [[TransferReporter.Entry]] {
            lock.lock()
            defer { lock.unlock() }
            return lists
        }

        var sendTimes: [Date] {
            lock.lock()
            defer { lock.unlock() }
            return times
        }

        /// Wait until `condition` holds for the lists sent so far.
        func wait(until condition: ([[TransferReporter.Entry]]) -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(TransferReporterTests.timeout)
            while Date() < deadline {
                if condition(all) {
                    return true
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return condition(all)
        }
    }

    private func makeReporter() -> (TransferReporter, Sent) {
        let sent = Sent()
        let reporter = TransferReporter(interval: Self.interval) { json in
            sent.append(json)
        }
        return (reporter, sent)
    }

    @Test("A transfer is listed with its bytes and removed when it ends")
    func beginProgressEnd() async throws {
        let (reporter, sent) = makeReporter()
        let progress = Progress(totalUnitCount: 0)

        let token = reporter.begin(
            identifier: NSFileProviderItemIdentifier("item"),
            relativePath: "Documents/a.bin",
            fileName: "a.bin",
            direction: .upload,
            expectedBytes: 1000,
            progress: progress
        )

        #expect(await sent.wait { $0.last?.first?.totalBytes == 1000 })
        let first = try #require(sent.all.last?.first)
        #expect(first.identifier == "item")
        #expect(first.relativePath == "Documents/a.bin")
        #expect(first.fileName == "a.bin")
        #expect(first.direction == .upload)
        #expect(first.completedBytes == 0)

        progress.totalUnitCount = 2000
        progress.completedUnitCount = 500
        #expect(await sent.wait { $0.last?.first?.completedBytes == 500 && $0.last?.first?.totalBytes == 2000 })

        reporter.end(token)
        #expect(await sent.wait { $0.last?.isEmpty == true })
    }

    @Test("Several transfers are listed oldest first")
    func order() async {
        let (reporter, sent) = makeReporter()

        reporter.begin(identifier: NSFileProviderItemIdentifier("1"), relativePath: "1", fileName: "1", direction: .download, expectedBytes: 1, progress: Progress())
        reporter.begin(identifier: NSFileProviderItemIdentifier("2"), relativePath: "2", fileName: "2", direction: .upload, expectedBytes: 1, progress: Progress())

        #expect(await sent.wait { $0.last?.map(\.identifier) == ["1", "2"] })
        #expect(sent.all.last?.map(\.direction) == [.download, .upload])
    }

    @Test("Progress changes are sent at most once per interval")
    func throttled() async {
        let (reporter, sent) = makeReporter()
        let progress = Progress(totalUnitCount: 100)
        reporter.begin(identifier: NSFileProviderItemIdentifier("item"), relativePath: "a", fileName: "a", direction: .upload, expectedBytes: 100, progress: progress)

        for completed in 1 ... 100 {
            progress.completedUnitCount = Int64(completed)
        }

        #expect(await sent.wait { $0.last?.first?.completedBytes == 100 })
        // The first list goes out at once, the hundred changes after it in at most a few more.
        #expect(sent.all.count <= 3)

        let times = sent.sendTimes
        for index in times.indices.dropFirst() {
            // Allow a little timer slack.
            #expect(times[index].timeIntervalSince(times[index - 1]) >= Self.interval * 0.8)
        }
    }

    @Test("An unchanged list is not sent again, but publishNow always sends")
    func unchangedAndPublishNow() async {
        let (reporter, sent) = makeReporter()
        let progress = Progress(totalUnitCount: 10)
        reporter.begin(identifier: NSFileProviderItemIdentifier("item"), relativePath: "a", fileName: "a", direction: .download, expectedBytes: 10, progress: progress)
        #expect(await sent.wait { $0.count == 1 })

        // Same value again: no change, nothing sent.
        progress.completedUnitCount = 0
        try? await Task.sleep(nanoseconds: UInt64(Self.interval * 2 * 1_000_000_000))
        #expect(sent.all.count == 1)

        reporter.publishNow()
        #expect(await sent.wait { $0.count == 2 })
        #expect(sent.all.last?.count == 1)
    }

    @Test("Progress after the end is ignored")
    func progressAfterEnd() async {
        let (reporter, sent) = makeReporter()
        let progress = Progress(totalUnitCount: 10)
        let token = reporter.begin(identifier: NSFileProviderItemIdentifier("item"), relativePath: "a", fileName: "a", direction: .download, expectedBytes: 10, progress: progress)
        reporter.end(token)
        progress.completedUnitCount = 5

        #expect(await sent.wait { $0.last?.isEmpty == true })
        try? await Task.sleep(nanoseconds: UInt64(Self.interval * 2 * 1_000_000_000))
        #expect(sent.all.last?.isEmpty == true)
        #expect(reporter.snapshot() == "[]")
    }

    @Test("cancelAll cancels every running transfer and end reports it")
    func cancelAll() {
        let (reporter, _) = makeReporter()
        let upload = Progress(totalUnitCount: 10)
        let download = Progress(totalUnitCount: 10)
        let uploadToken = reporter.begin(identifier: NSFileProviderItemIdentifier("u"), relativePath: "u", fileName: "u", direction: .upload, expectedBytes: 10, progress: upload)
        let downloadToken = reporter.begin(identifier: NSFileProviderItemIdentifier("d"), relativePath: "d", fileName: "d", direction: .download, expectedBytes: 10, progress: download)

        #expect(reporter.cancelAll() == 2)
        #expect(upload.isCancelled)
        #expect(download.isCancelled)
        #expect(reporter.end(uploadToken))
        #expect(reporter.end(downloadToken))
        #expect(reporter.cancelAll() == 0)
    }

    @Test("cancel(under:) cancels only the transfers inside the folder")
    func cancelUnderFolder() {
        let (reporter, _) = makeReporter()
        let begin = { (path: String) -> (UUID, Progress) in
            let progress = Progress(totalUnitCount: 10)
            let token = reporter.begin(identifier: NSFileProviderItemIdentifier(path), relativePath: path, fileName: path, direction: .upload, expectedBytes: 10, progress: progress)
            return (token, progress)
        }
        let child = begin("Download/A/x.exe")
        let grandchild = begin("Download/A/B/y.sys")
        let sibling = begin("Download/AB/z.exe")
        let folderItself = begin("Download/A")

        #expect(reporter.cancel(under: "Download/A") == 2)
        #expect(child.1.isCancelled)
        #expect(grandchild.1.isCancelled)
        #expect(!sibling.1.isCancelled)
        #expect(!folderItself.1.isCancelled)
        #expect(reporter.end(child.0))
        #expect(reporter.end(grandchild.0))
        #expect(!reporter.end(sibling.0))
        #expect(!reporter.end(folderItself.0))
    }

    @Test("A transfer that ends on its own was not cancelled")
    func endWithoutCancel() {
        let (reporter, _) = makeReporter()
        let token = reporter.begin(identifier: NSFileProviderItemIdentifier("item"), relativePath: "a", fileName: "a", direction: .download, expectedBytes: 1, progress: Progress())
        #expect(!reporter.end(token))
    }

    @Test("The list is capped")
    func capped() {
        let (reporter, _) = makeReporter()
        for index in 0 ..< TransferReporter.maximumReportedEntries + 5 {
            reporter.begin(identifier: NSFileProviderItemIdentifier("\(index)"), relativePath: "\(index)", fileName: "\(index)", direction: .upload, expectedBytes: 1, progress: Progress())
        }

        let listed = (try? JSONDecoder().decode([TransferReporter.Entry].self, from: Data(reporter.snapshot().utf8))) ?? []
        #expect(listed.count == TransferReporter.maximumReportedEntries)
        #expect(listed.first?.identifier == "0")
    }
}
