//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation

///
/// Runs a piece of work at most once at a time. Requests that arrive while it runs are merged into one more run after
/// it, so a burst of requests costs at most two runs, and the last request is always followed by a complete run.
///
/// The work gets a `done` callback to call when it has finished. A run that has not called it within `timeout` counts
/// as finished, so one lost callback can't stop all later runs; its late `done` is then ignored.
///
final class CoalescingRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var pending = false
    private var currentRun = 0
    private let timeout: TimeInterval
    private let work: (_ done: @escaping @Sendable () -> Void) -> Void

    init(timeout: TimeInterval = 30 * 60, work: @escaping (_ done: @escaping @Sendable () -> Void) -> Void) {
        self.timeout = timeout
        self.work = work
    }

    func request() {
        let start: Int? = lock.withLock {
            if running {
                pending = true
                return nil
            }
            running = true
            currentRun += 1
            return currentRun
        }
        if let start {
            run(start)
        }
    }

    private func run(_ thisRun: Int) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [self] in
            finish(thisRun)
        }
        work { [self] in
            finish(thisRun)
        }
    }

    private func finish(_ run: Int) {
        // The next run's number is taken under the lock, so a second `done` (or the timeout) of this run can't start
        // another one.
        let next: Int? = lock.withLock {
            guard running, run == currentRun else {
                return nil
            }
            guard pending else {
                running = false
                return nil
            }
            pending = false
            currentRun += 1
            return currentRun
        }
        if let next {
            // Not from inside the finished run's callback.
            DispatchQueue.global(qos: .utility).async { self.run(next) }
        }
    }
}
