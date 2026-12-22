import Foundation
import MobileCore
import MobileDevices
import Testing

@testable import MobileDeviceHub

struct SetterHarness {
    let clock = SteppedClock()
    let device: FakeFoldable
    let hub: FakeDeviceHubControl

    init(_ hinge: FoldPosture?, script: FakeDeviceHubControl.Script = .init(), configure: (inout FakeFoldable.State) -> Void = { _ in }) {
        device = FakeFoldable(hinge, clock: clock)
        device.update(configure)
        hub = FakeDeviceHubControl(device, script: script)
    }

    var setter: SimulatorPostureSetter {
        SimulatorPostureSetter(reader: device.reader, deviceHub: hub, simulators: device, clock: clock.clock)
    }

    func set(_ posture: FoldPosture, timeout: Duration = SimulatorPostureSetter.defaultTimeout) async throws -> SimulatorPostureChange {
        try await setter.setPosture(posture, of: Example.fold.udid, timeout: timeout)
    }

    func failure(_ posture: FoldPosture) async throws -> SimulatorPostureChangeFailure {
        do {
            let change = try await set(posture)
            Issue.record("Expected a failure, got \(change)")
            throw ExampleError()
        } catch let failure as SimulatorPostureChangeFailure {
            return failure
        }
    }
}

@Suite("Simulator posture setter")
struct SimulatorPostureSetterTests {
    @Test("A device already in the posture is not touched")
    func alreadyThere() async throws {
        let harness = SetterHarness(.opened)
        let change = try await harness.set(.opened)
        #expect(change.changed == false)
        #expect(change.session == nil)
        #expect(change.recovery == .none)
        #expect(harness.hub.script.availabilityCalls == 0)
        #expect(harness.hub.script.sessions == 0)
    }

    @Test("A press that reads back on the first read succeeds")
    func pressAndMatch() async throws {
        let harness = SetterHarness(.opened)
        let change = try await harness.set(.halfOpened)
        #expect(change.posture == .halfOpened)
        #expect(change.changed == true)
        #expect(change.observation.known == .halfOpened)
        #expect(change.before.known == .opened)
        #expect(change.session?.pressAttempts == 1)
        #expect(harness.device.current.presses == [.partiallyOpen])
    }

    @Test("A fold that lands only on the second press succeeds")
    func secondPress() async throws {
        let harness = SetterHarness(.opened) { state in
            state.pressEffect = { pose, current, number in number == 1 ? current : pose.posture }
        }
        let change = try await harness.set(.closed)
        #expect(change.posture == .closed)
        #expect(harness.device.current.presses == [.closed, .closed])
    }

    @Test("A fold that never reads back presses twice and is posture_not_reached")
    func neverReached() async throws {
        let harness = SetterHarness(.opened) { state in
            state.pressEffect = { _, _, _ in .halfOpened }
        }
        let failure = try await harness.failure(.closed)
        #expect(failure.kind == .postureNotReached)
        #expect(failure.kind.rawValue == "posture_not_reached")
        #expect(failure.acted)
        #expect(failure.observation?.known == .halfOpened)
        #expect(harness.device.current.presses == [.closed, .closed])
        #expect(failure.session?.pressAttempts == 2)
    }

    @Test("A press whose hinge cannot be read back is posture_unknown, never success")
    func unreadable() async throws {
        let harness = SetterHarness(.opened) { $0.logBreaksOnPress = true }
        let failure = try await harness.failure(.closed)
        #expect(failure.kind == .postureUnknown)
        #expect(failure.acted)
        #expect(failure.observation?.known == nil)
        #expect(harness.device.current.presses == [.closed, .closed])
    }

    @Test("A first read that cannot tell leaves changed unknown")
    func unknownBefore() async throws {
        let harness = SetterHarness(nil)
        let change = try await harness.set(.opened)
        #expect(change.changed == nil)
        #expect(change.before.known == nil)
        #expect(change.observation.known == .opened)
    }

    @Test("Unavailable Device Hub fails with its kind and touches nothing")
    func unavailable() async throws {
        let cases: [(DeviceHubAvailability, String)] = [
            (.accessibilityNotGranted(hostApp: "ExampleTerminal"), "accessibility_not_granted"),
            (.noDesktopSession, "desktop_session_missing"),
            (.notInstalled, "device_hub_not_running"),
            (
                .multipleCopies([DeviceHubApp(path: "/a/DeviceHub.app"), DeviceHubApp(path: "/b/DeviceHub.app")]),
                "device_hub_multiple_copies"
            ),
            (.chosenCopyInvalid(path: "/a/Missing.app", reason: .pathMissing), "device_hub_invalid_copy"),
            (
                .chosenCopyInvalid(path: "/a/ExampleApp.app", reason: .notDeviceHub(bundleIdentifier: "com.example.app")),
                "device_hub_invalid_copy"
            ),
            (.unsupportedHost, "unsupported_host"),
        ]
        for (availability, kind) in cases {
            let harness = SetterHarness(.opened, script: .init(availability: availability))
            let failure = try await harness.failure(.closed)
            #expect(failure.kind.rawValue == kind)
            #expect(!failure.acted)
            #expect(failure.deviceHubError == .unavailable(availability))
            #expect(failure.deviceHubInvalidCopyReason == availability.invalidCopyReason)
            #expect(failure.before.known == .opened)
            #expect(harness.device.current.presses.isEmpty)
            #expect(harness.hub.script.sessions == 0)
        }
    }

    @Test("Each session error before a press maps to its kind with nothing acted")
    func sessionErrors() async throws {
        let cases: [(DeviceHubError, String)] = [
            (.busy(ownerPID: 12, waitedSeconds: 45), "device_hub_busy"),
            (.deviceNotShown(reason: "hidden"), "device_hub_device_not_shown"),
            (.controlsMissing(found: 0), "device_hub_controls_missing"),
            (.selectionChanged, "device_hub_selection_changed"),
            (.timedOut(phase: "show_device", accessibilityTimeouts: 9), "device_hub_timeout"),
            (.accessibility(code: -25_200, phase: "select"), "device_hub_accessibility_error"),
            (.launchFailed(path: "/a/DeviceHub.app", reason: "no"), "device_hub_not_running"),
        ]
        for (error, kind) in cases {
            let harness = SetterHarness(.opened, script: .init(sessionError: error))
            let failure = try await harness.failure(.closed)
            #expect(failure.kind.rawValue == kind)
            #expect(!failure.acted)
            #expect(failure.deviceHubError == error)
        }
    }

    @Test("A same-named booted twin is refused before any session")
    func nameTwin() async throws {
        let harness = SetterHarness(.opened) { state in
            state.simulators.append(
                Simulator(
                    udid: "00000000-0000-0000-0000-0000000000C1", name: Example.fold.name, state: .booted,
                    runtimeIdentifier: FakeFoldable.runtime))
        }
        let failure = try await harness.failure(.closed)
        #expect(failure.kind == .deviceHub(.nameAmbiguous))
        #expect(harness.hub.script.sessions == 0)
    }

    @Test("A session that fails after a press is decided by one more read")
    func failsAfterPress() async throws {
        let stuck = SetterHarness(.opened, script: .init(failPress: (2, .selectionChanged))) { state in
            state.pressEffect = { _, _, _ in nil }
        }
        let failure = try await stuck.failure(.closed)
        #expect(failure.acted)
        #expect(failure.kind == .postureNotReached)
        #expect(failure.deviceHubError == .selectionChanged)
        #expect(failure.observation?.known == .opened)
        #expect(failure.session?.selectionRestored == false)

        let reached = SetterHarness(.opened, script: .init(failPress: (2, .selectionChanged))) { state in
            state.staleAfterClose = [true]
        }
        let change = try await reached.set(.closed)
        #expect(change.posture == .closed)
        #expect(change.session?.selectionRestored == false)
        #expect(reached.device.current.presses == [.closed])
    }

    @Test("A check that fails before the first press is not acted, and carries the session")
    func failsBeforePress() async throws {
        let harness = SetterHarness(.opened, script: .init(failPress: (1, .selectionChanged)))
        let failure = try await harness.failure(.closed)
        #expect(!failure.acted)
        #expect(failure.kind == .deviceHub(.selectionChanged))
        #expect(failure.session?.selectionChanged == true)
        #expect(failure.session?.selectionRestored == false)

        let stale = SetterHarness(.closed, script: .init(failPress: (1, .selectionChanged))) { $0.displayStale = true }
        let change = try await stale.set(.closed)
        #expect(change.recovery == .notAttempted)
        #expect(change.session?.selectionRestored == false)
    }

    @Test("A press that was sent and then failed is acted")
    func failsWhileSending() async throws {
        let harness = SetterHarness(.opened, script: .init(failSentPress: (1, .accessibility(code: -25_200, phase: "press"))))
        let failure = try await harness.failure(.closed)
        #expect(failure.acted)
        #expect(failure.kind == .postureNotReached)
    }

    @Test("A conformer without the newer requirements counts a press as sent and reports successes")
    func defaultRequirements() async throws {
        struct Controls: DeviceHubPoseControls {
            func press(_ pose: DeviceHubPose) async throws -> DeviceHubPressReport { throw DeviceHubError.selectionChanged }
        }
        let acted = ActedFlag()
        await #expect(throws: DeviceHubError.selectionChanged) { _ = try await Controls().press(.closed, onSent: { acted.set() }) }
        #expect(acted.value)
    }

    @Test("Closing to a stale display presses Partially Open then Closed and reports it fixed")
    func staleRepaired() async throws {
        let harness = SetterHarness(.opened) { state in
            state.staleAfterClose = [true, false]
        }
        let change = try await harness.set(.closed)
        #expect(change.recovery == .reclosed)
        #expect(change.activeDisplayStale == false)
        #expect(harness.device.current.presses == [.closed, .partiallyOpen, .closed])
    }

    @Test("A repair that leaves the display stale is still a success, flagged")
    func staleNotRepaired() async throws {
        let harness = SetterHarness(.opened) { state in
            state.staleAfterClose = [true, true]
        }
        let change = try await harness.set(.closed)
        #expect(change.posture == .closed)
        #expect(change.recovery == .failed)
        #expect(change.activeDisplayStale == true)
        #expect(harness.device.current.presses == [.closed, .partiallyOpen, .closed])
    }

    @Test("A good close with too little time left for the repair is a success with nothing more pressed")
    func staleWithoutBudget() async throws {
        let harness = SetterHarness(.opened) { $0.staleAfterClose = [true] }
        let change = try await harness.set(.closed, timeout: .seconds(15))
        #expect(change.posture == .closed)
        #expect(change.recovery == .notAttempted)
        #expect(change.activeDisplayStale == true)
        #expect(harness.device.current.presses == [.closed])
    }

    @Test("A repair that ends half open is posture_not_reached")
    func repairStuckHalfOpen() async throws {
        let harness = SetterHarness(.opened) { state in
            state.staleAfterClose = [true]
        }
        harness.device.update { state in
            state.pressEffect = { pose, _, number in number >= 3 ? .halfOpened : pose.posture }
        }
        let failure = try await harness.failure(.closed)
        #expect(failure.kind == .postureNotReached)
        #expect(failure.observation?.known == .halfOpened)
    }

    @Test("Already closed with a stale display is repaired when Device Hub can be used, else left with the flag")
    func alreadyClosedStale() async throws {
        let repaired = SetterHarness(.closed) { state in
            state.displayStale = true
            state.staleAfterClose = [false]
        }
        let change = try await repaired.set(.closed)
        #expect(change.changed == false)
        #expect(change.recovery == .reclosed)
        #expect(repaired.device.current.presses == [.partiallyOpen, .closed])

        let unavailable = SetterHarness(.closed, script: .init(availability: .noDesktopSession)) { state in
            state.displayStale = true
        }
        let left = try await unavailable.set(.closed)
        #expect(left.changed == false)
        #expect(left.recovery == .notAttempted)
        #expect(left.activeDisplayStale == true)
        #expect(unavailable.device.current.presses.isEmpty)
    }

    @Test("A simulator that is missing, shut down, or has one display is refused")
    func refusals() async throws {
        let missing = SetterHarness(.opened) { $0.simulators = [] }
        await #expect(throws: MobileKitError.self) { _ = try await missing.set(.closed) }

        let shutdown = SetterHarness(.opened) { state in
            state.simulators = [
                Simulator(udid: Example.fold.udid, name: Example.fold.name, state: .shutdown, runtimeIdentifier: FakeFoldable.runtime)
            ]
        }
        await #expect(throws: MobileKitError.invalidRequest("Simulator \(Example.fold.udid) is not booted")) {
            _ = try await shutdown.set(.closed)
        }

        let single = SetterHarness(.opened) { $0.displayCount = 1 }
        await #expect(throws: FoldPostureReadError.singleDisplay) { _ = try await single.set(.closed) }
        #expect(single.hub.script.sessions == 0)
    }

    @Test("Failure kinds keep their stable names")
    func names() {
        #expect(
            DeviceHubFailureKind.allCases.map(\.rawValue) == [
                "unsupported_host", "desktop_session_missing", "accessibility_not_granted", "device_hub_not_running",
                "device_hub_invalid_copy", "device_hub_multiple_copies", "device_hub_busy", "device_hub_device_not_shown",
                "device_hub_name_ambiguous",
                "device_hub_controls_missing", "device_hub_selection_changed", "device_hub_timeout", "device_hub_accessibility_error",
            ])
        #expect(SimulatorPostureFailureKind.postureUnknown.rawValue == "posture_unknown")
        #expect(DeviceHubPose(.halfOpened) == .partiallyOpen)
        #expect(DeviceHubPose.allCases.map(\.posture) == [.closed, .halfOpened, .opened])
    }
}
