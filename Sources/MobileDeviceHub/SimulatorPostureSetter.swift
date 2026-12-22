import Foundation
import Logging
import MobileCore
import MobileDevices
import SwiftyShell
import Synchronization

/// Lists simulators, so a posture change can find the target's name and same-named twins.
public protocol SimulatorListing: Sendable {
    /// Every simulator; `availableOnly` drops ones whose runtime is missing.
    func list(availableOnly: Bool) async throws -> [Simulator]
}

extension SimulatorManager: SimulatorListing {}

/// Sets a foldable iOS simulator's posture by pressing Device Hub's pose buttons, and verifies it
/// from the simulator's hinge log.
///
/// The steps: read the posture; if it is already the requested one, touch nothing. Otherwise check
/// Device Hub can be used and that no other booted simulator shares the target's name (the window
/// title is what ties the buttons to a device), press, and read the hinge back for up to
/// eight seconds; if it settled elsewhere or could not be read, press once more and read
/// again. A repeated press on the pose the device is in does nothing, so this cannot overshoot.
///
/// After closing, if the hinge says closed but the display read still names the inner display on
/// two reads a second apart, it presses Partially Open then Closed once to make iOS publish its
/// display layout again; it never launches an app to do so. With too little time left for both
/// presses it leaves the display as it is and reports ``StaleDisplayRecovery/notAttempted``. A repair that does not help is still
/// a success, with ``SimulatorPostureChange/recovery`` set to ``StaleDisplayRecovery/failed``.
///
/// A press that cannot be read back is never a success.
public struct SimulatorPostureSetter: Sendable {
    /// The default overall time budget: three minutes. The first fold of a new simulator can take a
    /// minute and a half, most of it Device Hub loading the device; later changes take seconds.
    public static let defaultTimeout: Duration = .seconds(180)

    /// Waits and budgets.
    struct Timing: Sendable {
        /// How long one round of read-back may take after a press.
        var readBack: Duration = .seconds(8)
        var readPoll: Duration = .milliseconds(250)
        /// How long the stale-display repair may take.
        var recovery: Duration = .seconds(25)
        /// The gap between two display reads that must agree before a display counts as stale, and
        /// before a transient first read is repeated.
        var settle: Duration = .seconds(1)
    }

    let reader: SimulatorPostureReader
    let deviceHub: any DeviceHubControlling
    let simulators: any SimulatorListing
    let clock: AutomationClock
    let timing: Timing
    let logger = Logger.forType(SimulatorPostureSetter.self)

    init(
        reader: SimulatorPostureReader,
        deviceHub: any DeviceHubControlling,
        simulators: any SimulatorListing,
        clock: AutomationClock,
        timing: Timing
    ) {
        self.reader = reader
        self.deviceHub = deviceHub
        self.simulators = simulators
        self.clock = clock
        self.timing = timing
    }

    /// Creates a setter from its parts.
    public init(
        reader: SimulatorPostureReader,
        deviceHub: any DeviceHubControlling,
        simulators: any SimulatorListing,
        clock: AutomationClock
    ) {
        self.init(reader: reader, deviceHub: deviceHub, simulators: simulators, clock: clock, timing: Timing())
    }

    /// Creates a setter for this Mac that runs `simctl` and `devicectl` in `shell`.
    ///
    /// - Parameters:
    ///   - shell: Runs `simctl` and `devicectl`.
    ///   - lockDirectory: The Device Hub host lock's directory; see ``DeviceHubLock``.
    ///   - deviceHubApplication: The path of the Device Hub copy to use, for example one a
    ///     `device_hub_multiple_copies` failure listed in
    ///     ``SimulatorPostureChangeFailure/deviceHubCandidates``. `nil` picks automatically.
    public init(
        shell: ShellContext = .init(), lockDirectory: URL = DeviceHubLock.defaultDirectory(), deviceHubApplication: String? = nil
    ) {
        self.init(
            reader: SimulatorPostureReader(shell: shell),
            deviceHub: DeviceHubController.system(lockDirectory: lockDirectory, application: deviceHubApplication),
            simulators: SimulatorManager(shell: shell),
            clock: .system)
    }

    /// Folds the booted simulator `udid` into `posture` and verifies it.
    ///
    /// - Parameters:
    ///   - posture: The posture to reach.
    ///   - udid: The booted simulator.
    ///   - timeout: The overall budget; the selection restore runs on its own short budget after it.
    ///   - deviceHubApplication: The path of the Device Hub copy to use for this call, replacing the
    ///     setter's own choice; for example one of the
    ///     ``SimulatorPostureChangeFailure/deviceHubCandidates`` an earlier call listed. `nil` keeps
    ///     the setter's choice.
    /// - Throws: ``SimulatorPostureChangeFailure`` when the posture was not reached or Device Hub
    ///   could not be used; `FoldPostureReadError.singleDisplay` for a simulator with one display;
    ///   `MobileKitError.notFound` or `.invalidRequest` for a simulator that does not exist or is
    ///   not booted; `CancellationError`.
    public func setPosture(
        _ posture: FoldPosture, of udid: String, timeout: Duration = defaultTimeout, deviceHubApplication: String? = nil
    ) async throws
        -> SimulatorPostureChange
    {
        let deviceHub = deviceHubApplication.map { self.deviceHub.choosing(application: $0) } ?? self.deviceHub
        let deadline = clock.now().addingTimeInterval(timeout.timeInterval)
        let metadata: Logger.Metadata = ["device": "\(udid)", "state": "\(posture.rawValue)"]
        logger.info("Setting simulator posture", metadata: metadata)
        let (target, twins) = try await lookUp(udid)
        let before = try await firstRead(udid)
        if before.known == posture {
            guard posture == .closed, before.activeDisplayStale == true else {
                logger.info("Simulator already in the posture", metadata: metadata)
                return SimulatorPostureChange(
                    posture: posture, changed: false, before: before, observation: before, recovery: .none, session: nil)
            }
            return try await repairAlreadyClosed(target, twins: twins, before: before, deviceHub: deviceHub, deadline: deadline)
        }
        let availability = await deviceHub.availability()
        guard availability.canControl else {
            logger.info("Device Hub cannot be used", metadata: metadata.merging(["reason": "\(availability)"]) { $1 })
            let error = DeviceHubError.unavailable(availability)
            throw SimulatorPostureChangeFailure(
                kind: .deviceHub(error.kind), requested: posture, acted: false, before: before, deviceHubError: error)
        }
        guard twins == 0 else {
            let error = DeviceHubError.nameAmbiguous(name: target.name)
            throw SimulatorPostureChangeFailure(
                kind: .deviceHub(error.kind), requested: posture, acted: false, before: before, deviceHubError: error)
        }
        let acted = ActedFlag()
        let ended = SessionReportBox()
        let outcome: DriveOutcome
        do {
            let result = try await deviceHub.withPoseControls(for: target, deadline: deadline, sessionEnded: ended.set) {
                controls in
                try await drive(posture, udid: udid, controls: controls, acted: acted, deadline: deadline)
            }
            outcome = result.value
        } catch let error as DeviceHubError {
            guard acted.value else {
                logger.info(
                    "Device Hub session failed before any press", metadata: metadata.merging(["error": "\(error.kind.rawValue)"]) { $1 })
                throw SimulatorPostureChangeFailure(
                    kind: .deviceHub(error.kind), requested: posture, acted: false, before: before, deviceHubError: error,
                    session: ended.report)
            }
            logger.error("Device Hub session failed after a press", metadata: metadata.merging(["error": "\(error)"]) { $1 })
            outcome = try await settledAfterFailure(posture, udid: udid)
            if case .reached(let final, let recovery) = outcome {
                return SimulatorPostureChange(
                    posture: posture, changed: before.known.map { $0 != posture }, before: before, observation: final,
                    recovery: recovery, session: ended.report)
            }
            throw failure(outcome, requested: posture, before: before, deviceHubError: error, session: ended.report)
        }
        switch outcome {
        case .reached(let final, let recovery):
            logger.info("Simulator posture set", metadata: metadata.merging(["recovery": "\(recovery.rawValue)"]) { $1 })
            return SimulatorPostureChange(
                posture: posture, changed: before.known.map { $0 != posture }, before: before, observation: final,
                recovery: recovery, session: ended.report)
        case .notReached, .unknown:
            logger.info("Simulator posture not confirmed", metadata: metadata)
            throw failure(outcome, requested: posture, before: before, deviceHubError: nil, session: ended.report)
        }
    }

    // MARK: - Steps

    /// The target's name and how many other booted simulators share it.
    private func lookUp(_ udid: String) async throws -> (DeviceHubTarget, Int) {
        let all = try await simulators.list(availableOnly: false)
        guard let simulator = all.first(where: { $0.udid == udid }) else {
            throw MobileKitError.notFound("No simulator has UDID \(udid)")
        }
        guard simulator.state == .booted else {
            throw MobileKitError.invalidRequest("Simulator \(udid) is not booted")
        }
        let twins = all.filter { $0.udid != udid && $0.state == .booted && $0.name == simulator.name }.count
        return (DeviceHubTarget(udid: udid, name: simulator.name), twins)
    }

    /// The posture before acting, read once more after a moment when the first read was transient.
    private func firstRead(_ udid: String) async throws -> FoldPostureObservation {
        let first = try await reader.posture(of: udid)
        guard first.known == nil, first.indeterminacy?.isTransient == true else { return first }
        try await clock.sleep(timing.settle)
        return try await reader.posture(of: udid)
    }

    /// A closed simulator whose display is stale: repair it when Device Hub can be used, and succeed
    /// either way unless a repair left the device in another posture.
    private func repairAlreadyClosed(
        _ target: DeviceHubTarget, twins: Int, before: FoldPostureObservation, deviceHub: any DeviceHubControlling, deadline: Date
    ) async throws -> SimulatorPostureChange {
        let ended = SessionReportBox()
        func unrepaired() -> SimulatorPostureChange {
            SimulatorPostureChange(
                posture: .closed, changed: false, before: before, observation: before, recovery: .notAttempted, session: ended.report)
        }
        guard twins == 0, await deviceHub.availability().canControl else {
            logger.info("Closed with a stale display; Device Hub cannot be used to repair it", metadata: ["device": "\(target.udid)"])
            return unrepaired()
        }
        let acted = ActedFlag()
        let outcome: DriveOutcome
        do {
            let result = try await deviceHub.withPoseControls(for: target, deadline: deadline, sessionEnded: ended.set) {
                controls in
                try await repairStaleClosed(udid: target.udid, observation: before, controls: controls, acted: acted, deadline: deadline)
            }
            outcome = result.value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error("Stale display repair failed", metadata: ["device": "\(target.udid)", "error": "\(error)"])
            guard acted.value else { return unrepaired() }
            let settled = try await settledAfterFailure(.closed, udid: target.udid)
            guard case .reached(let final, _) = settled else {
                throw failure(settled, requested: .closed, before: before, deviceHubError: error as? DeviceHubError, session: ended.report)
            }
            return SimulatorPostureChange(
                posture: .closed, changed: false, before: before, observation: final, recovery: .failed, session: ended.report)
        }
        guard case .reached(let final, let recovery) = outcome else {
            throw failure(outcome, requested: .closed, before: before, deviceHubError: nil, session: ended.report)
        }
        return SimulatorPostureChange(
            posture: .closed, changed: false, before: before, observation: final, recovery: recovery, session: ended.report)
    }

    /// After a session failed past a press: one read decides whether the posture was reached anyway.
    private func settledAfterFailure(_ posture: FoldPosture, udid: String) async throws -> DriveOutcome {
        let last = try await reader.posture(of: udid)
        return outcome(of: last, requested: posture, recovery: .none)
    }

    func outcome(of read: FoldPostureObservation, requested: FoldPosture, recovery: StaleDisplayRecovery) -> DriveOutcome {
        switch read.known {
        case requested: .reached(read, recovery)
        case nil: .unknown(read)
        default: .notReached(read)
        }
    }

    private func failure(
        _ outcome: DriveOutcome, requested: FoldPosture, before: FoldPostureObservation, deviceHubError: DeviceHubError?,
        session: DeviceHubSessionReport?
    ) -> SimulatorPostureChangeFailure {
        let (kind, last): (SimulatorPostureFailureKind, FoldPostureObservation) =
            switch outcome {
            case .notReached(let read): (.postureNotReached, read)
            case .unknown(let read): (.postureUnknown, read)
            case .reached(let read, _): (.postureUnknown, read)
            }
        return SimulatorPostureChangeFailure(
            kind: kind, requested: requested, acted: true, before: before, observation: last, deviceHubError: deviceHubError,
            session: session)
    }
}

/// How a session's presses ended.
enum DriveOutcome: Sendable, Equatable {
    case reached(FoldPostureObservation, StaleDisplayRecovery)
    case notReached(FoldPostureObservation)
    case unknown(FoldPostureObservation)
}

/// Set once the first press is sent: from then on the device may have moved.
final class ActedFlag: Sendable {
    private let state = Mutex(false)
    var value: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

/// Holds the report of a session that ended, whether it succeeded or failed.
final class SessionReportBox: Sendable {
    private let state = Mutex<DeviceHubSessionReport?>(nil)
    var report: DeviceHubSessionReport? { state.withLock { $0 } }
    func set(_ report: DeviceHubSessionReport) { state.withLock { $0 = report } }
}
