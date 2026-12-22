import Foundation
import MobileCore
import Synchronization
import XcrunKit

@testable import MobileDeviceHub
@testable import MobileDevices

/// A foldable simulator as its hinge log and display flags report it, moved by pose presses.
final class FakeFoldable: SimulatorLogReading, DeviceDisplayReading, SimulatorListing, Sendable {
    struct State: Sendable {
        var hinge: FoldPosture?
        /// The display flags name the inner display even when closed.
        var displayStale = false
        /// What each press does, given the pose, the current hinge, and the 1-based press number;
        /// `nil` leaves the hinge where it is.
        var pressEffect: @Sendable (DeviceHubPose, FoldPosture?, Int) -> FoldPosture? = { pose, _, _ in pose.posture }
        /// Whether the hinge log stops answering after the first press.
        var logBreaksOnPress = false
        /// Whether a close leaves the display stale, one entry per close; absent means fresh.
        var staleAfterClose: [Bool] = []
        /// Whether the hinge log can be read.
        var logReadable = true
        var displayCount = 2
        var simulators: [Simulator] = []
        var presses: [DeviceHubPose] = []
        var logReads = 0
    }

    private let state: Mutex<State>
    let clock: SteppedClock

    init(_ hinge: FoldPosture?, clock: SteppedClock) {
        self.clock = clock
        state = Mutex(State(hinge: hinge))
        state.withLock {
            $0.simulators = [Simulator(udid: Example.fold.udid, name: Example.fold.name, state: .booted, runtimeIdentifier: Self.runtime)]
        }
    }

    static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-3"

    var current: State { state.withLock { $0 } }

    func update(_ change: (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    func press(_ pose: DeviceHubPose) {
        state.withLock { state in
            state.presses.append(pose)
            if state.logBreaksOnPress { state.logReadable = false }
            guard let next = state.pressEffect(pose, state.hinge, state.presses.count) else { return }
            state.hinge = next
            if next == .closed {
                state.displayStale = state.staleAfterClose.isEmpty ? false : state.staleAfterClose.removeFirst()
            } else {
                state.displayStale = false
            }
        }
    }

    // MARK: - Sources

    func readLog(of udid: String, options: SimctlLogShowOptions, timeout: Duration) async throws -> SimctlLogResult {
        let (hinge, readable) = state.withLock { state -> (FoldPosture?, Bool) in
            state.logReads += 1
            return (state.hinge, state.logReadable)
        }
        guard readable else { throw MobileKitError.timedOut(operation: "log show", seconds: 10) }
        guard let hinge else { return SimctlLogResult(style: .compact, text: "Timestamp               Ty Process[PID:TID]\n") }
        let name =
            switch hinge {
            case .closed: "Closed"
            case .halfOpened: "PartiallyOpen"
            case .opened: "OpenFlat"
            }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let stamp = formatter.string(from: clock.now.addingTimeInterval(-5))
        let line =
            "\(stamp) Df SpringBoard[100:2a] [com.apple.locationd.Motion:DeviceState] Sending MagicPose event to client: "
            + "CMMagicPoseEvent hingeState:\(name) tabletopPose:Ambiguous"
        return SimctlLogResult(style: .compact, text: "Timestamp               Ty Process[PID:TID]\n\(line)\n")
    }

    func displays(on udid: String) async throws -> CoreDeviceDisplays {
        let (hinge, stale, count) = state.withLock { ($0.hinge, $0.displayStale, $0.displayCount) }
        let coverActive = hinge == .closed && !stale
        var entries = [Self.display(name: "LCD", width: 1398, height: 2034, active: coverActive)]
        if count > 1 {
            entries.append(Self.display(name: "LCD-1", width: 2007, height: 2853, active: !coverActive))
        }
        let json = "{\"displays\": [\(entries.joined(separator: ","))]}"
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        return CoreDeviceDisplays.parse(value)
    }

    func list(availableOnly: Bool) async throws -> [Simulator] {
        state.withLock { $0.simulators }
    }

    private static func display(name: String, width: Int, height: Int, active: Bool) -> String {
        """
        {"name": "\(name)", "uniqueId": "\(name)-id", "active": \(active), "backlightState": "activeOn", \
        "nativeSize": [\(width), \(height)], "type": {"integrated": {}}}
        """
    }

    var reader: SimulatorPostureReader {
        SimulatorPostureReader(logs: self, displays: self, clock: clock.clock)
    }
}

/// A Device Hub that presses the fake foldable, with scripted availability and failures.
final class FakeDeviceHubControl: DeviceHubControlling {
    struct Script: Sendable {
        var availability: DeviceHubAvailability = .running(DeviceHubApp(path: "/Applications/DeviceHub.app", processIdentifier: 1))
        /// Thrown when the session starts, before any press.
        var sessionError: DeviceHubError?
        /// Thrown by the press with this 1-based number after it was sent, instead of pressing.
        var failSentPress: (number: Int, error: DeviceHubError)?
        /// Thrown by the press with this 1-based number by the check before it, instead of pressing.
        var failPress: (number: Int, error: DeviceHubError)?
        var availabilityCalls = 0
        var sessions = 0
        /// The copies callers chose, in order.
        var chosen: [String?] = []
    }

    let device: FakeFoldable
    private let state: Mutex<Script>

    init(_ device: FakeFoldable, script: Script = Script()) {
        self.device = device
        state = Mutex(script)
    }

    var script: Script { state.withLock { $0 } }

    func availability() async -> DeviceHubAvailability {
        state.withLock {
            $0.availabilityCalls += 1
            return $0.availability
        }
    }

    func choosing(application: String?) -> any DeviceHubControlling {
        state.withLock { $0.chosen.append(application) }
        return self
    }

    func withPoseControls<T: Sendable>(
        for target: DeviceHubTarget,
        deadline: Date,
        _ body: @Sendable (any DeviceHubPoseControls) async throws -> T
    ) async throws -> (value: T, report: DeviceHubSessionReport) {
        try await withPoseControls(for: target, deadline: deadline, sessionEnded: { _ in }, body)
    }

    func withPoseControls<T: Sendable>(
        for target: DeviceHubTarget,
        deadline: Date,
        sessionEnded: @Sendable (DeviceHubSessionReport) -> Void,
        _ body: @Sendable (any DeviceHubPoseControls) async throws -> T
    ) async throws -> (value: T, report: DeviceHubSessionReport) {
        let error = state.withLock {
            $0.sessions += 1
            return $0.sessionError
        }
        if let error { throw error }
        let controls = Controls(hub: self)
        do {
            let value = try await body(controls)
            let report = DeviceHubSessionReport(
                window: .main, selectionChanged: true, selectionRestored: true, pressAttempts: controls.count)
            sessionEnded(report)
            return (value, report)
        } catch {
            sessionEnded(DeviceHubSessionReport(window: .main, selectionChanged: true, selectionRestored: false))
            throw error
        }
    }

    final class Controls: DeviceHubPoseControls {
        let hub: FakeDeviceHubControl
        private let presses = Mutex(0)

        init(hub: FakeDeviceHubControl) {
            self.hub = hub
        }

        var count: Int { presses.withLock { $0 } }

        func press(_ pose: DeviceHubPose) async throws -> DeviceHubPressReport {
            try await press(pose, onSent: {})
        }

        func press(_ pose: DeviceHubPose, onSent: @Sendable () -> Void) async throws -> DeviceHubPressReport {
            let number = presses.withLock { value -> Int in
                value += 1
                return value
            }
            if let fail = hub.script.failPress, fail.number == number { throw fail.error }
            onSent()
            if let fail = hub.script.failSentPress, fail.number == number { throw fail.error }
            hub.device.press(pose)
            return DeviceHubPressReport(attempts: 1, confirmedByAccessibility: true)
        }
    }
}
