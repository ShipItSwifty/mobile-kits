import Foundation
import MobileDevices

/// What was done about a closed simulator whose inner display still reported active.
public enum StaleDisplayRecovery: String, Sendable, Equatable {
    /// Nothing was needed: the display read agreed with the hinge, or caught up on its own.
    case none
    /// Partially Open then Closed was pressed and the display read caught up.
    case reclosed
    /// The repair ran and the display read still names the inner display. The posture is right,
    /// but screenshots may show the dark inner display until an app comes to the front.
    case failed
    /// The display was stale but no repair was started: Device Hub could not be used, its session
    /// failed before a press, or too little time was left.
    case notAttempted = "not_attempted"
}

/// A simulator posture change that reached the requested posture, verified by the hinge log.
public struct SimulatorPostureChange: Sendable, Equatable {
    /// The posture the device is in now, the one requested.
    public let posture: FoldPosture
    /// Whether the device was in another posture before; `nil` when the first read could not tell.
    public let changed: Bool?
    /// The read taken before anything was pressed.
    public let before: FoldPostureObservation
    /// The read that verified ``posture``, with the display evidence and
    /// `activeDisplayStale`.
    public let observation: FoldPostureObservation
    /// What was done about a stale display after closing.
    public let recovery: StaleDisplayRecovery
    /// The Device Hub session, when one ran, also one that failed after its press; `nil` when
    /// nothing had to be pressed. ``DeviceHubSessionReport/selectionRestoreFailed`` says whether Device
    /// Hub's earlier selection could not be put back.
    public let session: DeviceHubSessionReport?

    /// Creates a result.
    public init(
        posture: FoldPosture,
        changed: Bool?,
        before: FoldPostureObservation,
        observation: FoldPostureObservation,
        recovery: StaleDisplayRecovery,
        session: DeviceHubSessionReport?
    ) {
        self.posture = posture
        self.changed = changed
        self.before = before
        self.observation = observation
        self.recovery = recovery
        self.session = session
    }

    /// Whether the device is closed but its display read still names the inner display.
    public var activeDisplayStale: Bool? { observation.activeDisplayStale }
}

/// Why a posture change ended without the requested posture. The raw values are stable names for
/// reports and tool contracts.
public enum SimulatorPostureFailureKind: Sendable, Equatable, Hashable {
    /// Device Hub could not be used, or a session failed; see ``DeviceHubFailureKind``.
    case deviceHub(DeviceHubFailureKind)
    /// A press landed and the hinge settled on another posture.
    case postureNotReached
    /// A press was sent (or may have landed) and no read could tell the posture.
    case postureUnknown

    /// The stable name: the Device Hub kind's name, `posture_not_reached`, or `posture_unknown`.
    public var rawValue: String {
        switch self {
        case .deviceHub(let kind): kind.rawValue
        case .postureNotReached: "posture_not_reached"
        case .postureUnknown: "posture_unknown"
        }
    }
}

/// A posture change that did not end in the requested posture.
///
/// ``acted`` says whether the device may have moved. When it is `false` nothing was pressed, so
/// the device is as ``before`` read it. Deciding a verdict, an exit code, or what to tell a
/// person is the caller's job.
public struct SimulatorPostureChangeFailure: Error, Sendable, Equatable, LocalizedError {
    /// Why it failed.
    public let kind: SimulatorPostureFailureKind
    /// The posture asked for.
    public let requested: FoldPosture
    /// Whether a press was attempted, so the device may have moved.
    public let acted: Bool
    /// The read taken before anything was pressed.
    public let before: FoldPostureObservation
    /// The last read after acting; `nil` when nothing was pressed.
    public let observation: FoldPostureObservation?
    /// The Device Hub error behind a ``SimulatorPostureFailureKind/deviceHub(_:)`` kind.
    public let deviceHubError: DeviceHubError?
    /// The Device Hub session, also when it failed; `nil` when none began.
    /// ``DeviceHubSessionReport/selectionRestoreFailed`` says whether Device Hub's earlier selection could
    /// not be put back.
    public let session: DeviceHubSessionReport?

    /// Creates a failure.
    public init(
        kind: SimulatorPostureFailureKind,
        requested: FoldPosture,
        acted: Bool,
        before: FoldPostureObservation,
        observation: FoldPostureObservation? = nil,
        deviceHubError: DeviceHubError? = nil,
        session: DeviceHubSessionReport? = nil
    ) {
        self.kind = kind
        self.requested = requested
        self.acted = acted
        self.before = before
        self.observation = observation
        self.deviceHubError = deviceHubError
        self.session = session
    }

    /// The Device Hub copies to choose between when the failure is `device_hub_multiple_copies`;
    /// pass one's path as the chosen copy and run again. Empty for other failures.
    public var deviceHubCandidates: [DeviceHubApp] {
        deviceHubError?.candidates ?? []
    }

    /// What is wrong with the chosen Device Hub path when the failure is `device_hub_invalid_copy`;
    /// `nil` for other failures.
    public var deviceHubInvalidCopyReason: DeviceHubInvalidCopyReason? {
        deviceHubError?.invalidCopyReason
    }

    public var errorDescription: String? {
        switch kind {
        case .deviceHub:
            deviceHubError?.errorDescription ?? "Device Hub could not be used."
        case .postureNotReached:
            "The hinge settled on \(observation?.known?.rawValue ?? "another posture"), not \(requested.rawValue)."
        case .postureUnknown:
            "The posture could not be read back after pressing \(requested.rawValue)."
        }
    }
}
