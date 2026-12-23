import Foundation
import MobileCore
import Synchronization

/// A clock whose time moves only when something sleeps on it or a test advances it.
final class SteppedClock: Sendable {
    private let state: Mutex<(now: Date, sleeps: [Duration], overrun: TimeInterval)>

    init(now: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        state = Mutex((now, [], 0))
    }

    var now: Date { state.withLock { $0.now } }
    var sleeps: [Duration] { state.withLock { $0.sleeps } }

    func advance(by seconds: TimeInterval) {
        state.withLock { $0.now.addTimeInterval(seconds) }
    }

    /// Makes every later sleep take `seconds` longer than asked, as on a busy machine.
    func overrunSleeps(by seconds: TimeInterval) {
        state.withLock { $0.overrun = seconds }
    }

    var clock: AutomationClock {
        AutomationClock(
            now: { self.state.withLock { $0.now } },
            sleep: { duration in
                try Task.checkCancellation()
                self.state.withLock {
                    $0.now.addTimeInterval(duration.timeInterval + $0.overrun)
                    $0.sleeps.append(duration)
                }
                await Task.yield()
            },
            timeZone: TimeZone(identifier: "UTC") ?? .current
        )
    }
}
