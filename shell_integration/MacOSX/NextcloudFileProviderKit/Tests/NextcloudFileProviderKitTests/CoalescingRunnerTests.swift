//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@testable import NextcloudFileProviderKit
import XCTest

final class CoalescingRunnerTests: XCTestCase {
    /// Holds the `done` callbacks of started runs, so a test finishes them when it wants.
    private final class Runs: @unchecked Sendable {
        let lock = NSLock()
        var dones: [@Sendable () -> Void] = []
        var count: Int { lock.withLock { dones.count } }
        func add(_ done: @escaping @Sendable () -> Void) { lock.withLock { dones.append(done) } }
        func finish(_ index: Int) { lock.withLock { dones[index] }() }
    }

    private func waitFor(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testRequestsDuringARunAreMergedIntoOneMoreRun() {
        let runs = Runs()
        let runner = CoalescingRunner { runs.add($0) }

        runner.request()
        XCTAssertEqual(runs.count, 1)
        runner.request()
        runner.request()
        runner.request()
        XCTAssertEqual(runs.count, 1, "No second run while one is running")

        runs.finish(0)
        waitFor { runs.count == 2 }
        XCTAssertEqual(runs.count, 2, "Requests during the run cause exactly one more run")

        runs.finish(1)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(runs.count, 2, "Nothing pending: no further run")

        runner.request()
        XCTAssertEqual(runs.count, 3, "Idle again: a new request starts at once")
    }

    func testDoneCalledTwiceStartsOnlyOneMoreRun() {
        let runs = Runs()
        let runner = CoalescingRunner { runs.add($0) }
        runner.request()
        runner.request()
        runs.finish(0)
        runs.finish(0)
        waitFor { runs.count == 2 }
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(runs.count, 2)
    }

    func testRunThatNeverFinishesIsGivenUpAfterTheTimeout() {
        let runs = Runs()
        let runner = CoalescingRunner(timeout: 0.1) { runs.add($0) }
        runner.request()
        runner.request()
        waitFor { runs.count == 2 }
        XCTAssertEqual(runs.count, 2, "The pending request runs after the stuck run timed out")

        runs.finish(0) // late `done` of the timed-out run
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(runs.count, 2, "A late done of an old run is ignored")
    }
}
