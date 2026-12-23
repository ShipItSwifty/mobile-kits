import Foundation
import MobileCore
import Testing

@testable import MobileDeviceHub

@Suite("Device Hub expiry")
struct DeviceHubExpiryTests {
    /// Puts the clock `margin` seconds before the deadline, then presses with every press unacknowledged.
    private func pressNearDeadline(
        margin: TimeInterval, sleepOverrun: TimeInterval = 0
    ) async throws -> (
        press: DeviceHubPressReport, report: DeviceHubSessionReport, tree: FakeDeviceHubTree
    ) {
        var model = Example.model()
        model.pressFailures = Array(repeating: .cannotComplete, count: 4)
        let harness = try ControllerHarness(model)
        let clock = harness.clock
        let deadline = clock.now.addingTimeInterval(20)
        let (press, report) = try await harness.controller.withPoseControls(for: Example.target, deadline: deadline) { controls in
            clock.advance(by: deadline.timeIntervalSince(clock.now) - margin)
            clock.overrunSleeps(by: sleepOverrun)
            return try await controls.press(.closed)
        }
        return (press, report, harness.tree)
    }

    @Test("An unacknowledged press is not sent again after the deadline, and the selection is still put back")
    func noRepeatedPressAfterExpiry() async throws {
        let (press, report, tree) = try await pressNearDeadline(margin: 0.1)
        #expect(press.attempts == 1)
        #expect(!press.confirmedByAccessibility)
        #expect(tree.model.pressFailures.count == 3)
        #expect(report.selectionRestored == true)
    }

    @Test("A wait that overruns the deadline does not send the press again")
    func noRepeatedPressAfterOverrun() async throws {
        let (press, _, tree) = try await pressNearDeadline(margin: 1, sleepOverrun: 5)
        #expect(press.attempts == 1)
        #expect(!press.confirmedByAccessibility)
        #expect(tree.model.pressFailures.count == 3)
    }

    @Test("The selection is put back after a session that ran past its deadline")
    func restoreAfterExpiry() async throws {
        let harness = try ControllerHarness()
        let clock = harness.clock
        let (error, report) = try await harness.failingSession(timeout: 20) { controls in
            clock.advance(by: 60)
            return try await controls.press(.closed)
        }
        #expect(error == .timedOut(phase: "press", accessibilityTimeouts: 0))
        #expect(harness.tree.model.presses.isEmpty)
        #expect(report?.selectionRestored == true)
    }

    @Test("Neither a read nor an action is sent once the phase's deadline has passed")
    func noCallAfterExpiry() async throws {
        let clock = SteppedClock()
        let tree = FakeDeviceHubTree(Example.model(), clock: clock)
        let ax = AccessibilityCaller(tree: tree, clock: clock.clock, retryInterval: .milliseconds(250)) { nil }
        let phase = DeviceHubPhase(name: "find_window", deadline: clock.now)
        let expired = DeviceHubError.timedOut(phase: "find_window", accessibilityTimeouts: 0)
        await #expect(throws: expired) { try await ax.list(phase) { try await $0.windows() } }
        await #expect(throws: expired) { try await ax.act(phase) { try await $0.select(AXHandle(id: 1)) } }
        #expect(tree.model.calls == 0)
    }
}
