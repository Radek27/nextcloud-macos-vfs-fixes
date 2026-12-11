//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

struct LockedUploadRetryTests {
    private final class Recorder: @unchecked Sendable {
        private let queue = DispatchQueue(label: "LockedUploadRetryTests.Recorder")
        private var _requests: [String] = []
        private var _date = Date(timeIntervalSince1970: 1_000_000)

        var requests: [String] { queue.sync { _requests } }
        var date: Date {
            get { queue.sync { _date } }
            set { queue.sync { _date = newValue } }
        }

        func record(_ identifier: NSFileProviderItemIdentifier) {
            queue.sync { _requests.append(identifier.rawValue) }
        }
    }

    private struct RetryFailed: Error {}

    private let domain = NSFileProviderDomainIdentifier("test")
    private let log = FileProviderLogMock()

    private func makeRetry(_ recorder: Recorder, failing: Bool = false) -> LockedUploadRetry {
        LockedUploadRetry(now: { recorder.date }, requestRetry: { identifier, _ in
            recorder.record(identifier)
            if failing {
                throw RetryFailed()
            }
        })
    }

    @Test func releasedLockRetriesRefusedUpload() async {
        let recorder = Recorder()
        let retry = makeRetry(recorder)

        await retry.uploadWasRefused(ocId: "item1")
        let requested = await retry.lockWasReleased(ocId: "item1", domain: domain, log: log)

        #expect(requested)
        #expect(recorder.requests == ["item1"])
    }

    @Test func itemWithoutRefusedUploadIsNotRetried() async {
        let recorder = Recorder()
        let retry = makeRetry(recorder)

        let requested = await retry.lockWasReleased(ocId: "item1", domain: domain, log: log)

        #expect(!requested)
        #expect(recorder.requests.isEmpty)
    }

    @Test func successfulUploadForgetsItem() async {
        let recorder = Recorder()
        let retry = makeRetry(recorder)

        await retry.uploadWasRefused(ocId: "item1")
        await retry.uploadSucceeded(ocId: "item1")
        let requested = await retry.lockWasReleased(ocId: "item1", domain: domain, log: log)

        #expect(!requested)
        #expect(recorder.requests.isEmpty)
    }

    @Test func retriesOfTheSameItemAreSpacedOut() async {
        let recorder = Recorder()
        let retry = makeRetry(recorder)
        let start = recorder.date

        await retry.uploadWasRefused(ocId: "item1")
        #expect(await retry.lockWasReleased(ocId: "item1", domain: domain, log: log))

        // Refused again while the server still reports no lock: wait before the next request.
        await retry.uploadWasRefused(ocId: "item1")
        recorder.date = start.addingTimeInterval(LockedUploadRetry.minimumInterval - 1)
        #expect(!(await retry.lockWasReleased(ocId: "item1", domain: domain, log: log)))

        recorder.date = start.addingTimeInterval(LockedUploadRetry.minimumInterval)
        #expect(await retry.lockWasReleased(ocId: "item1", domain: domain, log: log))
        #expect(recorder.requests == ["item1", "item1"])
    }

    @Test func otherItemsAreIndependent() async {
        let recorder = Recorder()
        let retry = makeRetry(recorder)

        await retry.uploadWasRefused(ocId: "item1")
        await retry.uploadWasRefused(ocId: "item2")
        #expect(await retry.lockWasReleased(ocId: "item1", domain: domain, log: log))
        #expect(await retry.lockWasReleased(ocId: "item2", domain: domain, log: log))
        #expect(recorder.requests == ["item1", "item2"])
    }

    @Test func noDomainMeansNoRequest() async {
        let recorder = Recorder()
        let retry = makeRetry(recorder)

        await retry.uploadWasRefused(ocId: "item1")
        #expect(!(await retry.lockWasReleased(ocId: "item1", domain: nil, log: log)))
        #expect(recorder.requests.isEmpty)

        // The item is still remembered for a later release with a domain.
        #expect(await retry.lockWasReleased(ocId: "item1", domain: domain, log: log))
    }

    @Test func failedRequestIsReportedAsNotRequested() async {
        let recorder = Recorder()
        let retry = makeRetry(recorder, failing: true)

        await retry.uploadWasRefused(ocId: "item1")
        #expect(!(await retry.lockWasReleased(ocId: "item1", domain: domain, log: log)))
        #expect(recorder.requests == ["item1"])
    }
}
