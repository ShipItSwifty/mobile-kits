import Foundation
import MobileDevices

/// A pose button in Device Hub's action bar, by its position: Closed, Partially Open, Open.
///
/// The three buttons share one identifier and have no title, so their order is what tells them
/// apart; a press is only ever confirmed by reading the hinge back.
public enum DeviceHubPose: Int, Sendable, CaseIterable, Hashable {
    /// The leftmost button, "Closed".
    case closed = 0
    /// The middle button, "Partially Open".
    case partiallyOpen = 1
    /// The rightmost button, "Open".
    case open = 2

    /// The button that folds the device into `posture`.
    public init(_ posture: FoldPosture) {
        switch posture {
        case .closed: self = .closed
        case .halfOpened: self = .partiallyOpen
        case .opened: self = .open
        }
    }

    /// The posture this button folds the device into.
    public var posture: FoldPosture {
        switch self {
        case .closed: .closed
        case .partiallyOpen: .halfOpened
        case .open: .opened
        }
    }

    /// The button's English accessibility description, used only to reject a layout whose
    /// English labels are out of order.
    var englishDescription: String {
        switch self {
        case .closed: "Closed"
        case .partiallyOpen: "Partially Open"
        case .open: "Open"
        }
    }
}

/// The simulator whose pose controls to use.
public struct DeviceHubTarget: Sendable, Equatable {
    /// The simulator's UDID, which ties a sidebar row to the device.
    public let udid: String
    /// The simulator's name, which ties a window title (and so the visible pose buttons) to the device.
    public let name: String

    /// Creates a target.
    public init(udid: String, name: String) {
        self.udid = udid
        self.name = name
    }
}

/// One copy of Device Hub, running or installed.
public struct DeviceHubApp: Sendable, Equatable {
    /// The app bundle's path.
    public let path: String
    /// The running process, or `nil` for a copy that is not running.
    public let processIdentifier: Int32?
    /// `CFBundleShortVersionString`, when it could be read.
    public let version: String?

    /// Creates an app description.
    public init(path: String, processIdentifier: Int32? = nil, version: String? = nil) {
        self.path = path
        self.processIdentifier = processIdentifier
        self.version = version
    }
}

/// Whether Device Hub can be driven from this process now. Reading it sends no Accessibility
/// message to Device Hub and starts nothing.
public enum DeviceHubAvailability: Sendable, Equatable {
    /// One copy is running.
    case running(DeviceHubApp)
    /// None is running, and this copy would be started in the background: the one inside the
    /// Xcode `xcode-select -p` names, or the only one installed.
    case launchable(DeviceHubApp)
    /// Not a Mac.
    case unsupportedHost
    /// This process runs outside the Mac's desktop session, for example over SSH.
    case noDesktopSession
    /// macOS Accessibility is not granted to the app responsible for this process. `hostApp` is
    /// that app's name, when it could be found.
    case accessibilityNotGranted(hostApp: String?)
    /// No copy is running and none is installed.
    case notInstalled
    /// Several copies are running, or none is running and several are installed with none inside
    /// the selected Xcode. Nothing is guessed: the candidates are listed by path, with the process
    /// id of each running one, so a person can pick one and pass its path as the chosen copy.
    case multipleCopies([DeviceHubApp])
    /// The chosen copy is not a Device Hub app; `reason` says what is wrong with the path. Reported
    /// as ``DeviceHubFailureKind/invalidCopy``, not as a copy that is not running.
    case chosenCopyInvalid(path: String, reason: DeviceHubInvalidCopyReason)
    /// The chosen copy is not running but another copy is. A second Device Hub is not started next
    /// to the running one; quit it, or choose it instead.
    case chosenCopyNotRunning(chosen: DeviceHubApp, running: [DeviceHubApp])

    /// The copies a person can choose between when the choice was ambiguous or conflicted; empty
    /// otherwise.
    public var candidates: [DeviceHubApp] {
        switch self {
        case .multipleCopies(let apps): apps
        case .chosenCopyNotRunning(let chosen, let running): ([chosen] + running).sorted { $0.path < $1.path }
        default: []
        }
    }

    /// What is wrong with the chosen copy's path when it is not a Device Hub app; `nil` otherwise.
    public var invalidCopyReason: DeviceHubInvalidCopyReason? {
        guard case .chosenCopyInvalid(_, let reason) = self else { return nil }
        return reason
    }

    /// Whether a session can start: a copy is running or one would be launched.
    public var canControl: Bool {
        switch self {
        case .running, .launchable: true
        default: false
        }
    }

    /// The failure kind a session reports for this availability, or `nil` when it can start.
    public var failureKind: DeviceHubFailureKind? {
        switch self {
        case .running, .launchable: nil
        case .unsupportedHost: .unsupportedHost
        case .noDesktopSession: .desktopSessionMissing
        case .accessibilityNotGranted: .accessibilityNotGranted
        case .notInstalled: .notRunning
        case .chosenCopyInvalid: .invalidCopy
        case .multipleCopies, .chosenCopyNotRunning: .multipleCopies
        }
    }
}

/// Why a chosen Device Hub path cannot be used.
public enum DeviceHubInvalidCopyReason: Sendable, Equatable, Hashable, CustomStringConvertible {
    /// Nothing is at the path.
    case pathMissing
    /// Something is at the path, but no bundle identifier could be read from it, so it is not an
    /// app bundle or its `Info.plist` is unreadable.
    case unreadableBundle
    /// The path is an app bundle whose identifier is `bundleIdentifier`, not
    /// ``DeviceHubController/bundleIdentifier``.
    case notDeviceHub(bundleIdentifier: String)

    /// A sentence fragment for people, such as "nothing is at this path".
    public var description: String {
        switch self {
        case .pathMissing:
            "nothing is at this path"
        case .unreadableBundle:
            "it is not an app bundle, or its bundle identifier cannot be read"
        case .notDeviceHub(let identifier):
            "its bundle identifier is \(identifier), not \(DeviceHubController.bundleIdentifier)"
        }
    }
}

/// Which Device Hub window held the pose buttons.
public enum DeviceHubWindowKind: String, Sendable, Equatable {
    /// The main window, whose sidebar selection was used.
    case main
    /// A compact window already showing the device; no selection was changed.
    case compact
}

/// What a Device Hub session did, for reports.
public struct DeviceHubSessionReport: Sendable, Equatable {
    /// The window the pose buttons were pressed in; `nil` when none was found.
    public var window: DeviceHubWindowKind?
    /// Whether this session started Device Hub.
    public var launched: Bool
    /// Whether this session opened a main window because Device Hub was running without one.
    public var windowReopened: Bool
    /// Whether the main window's selection was changed to the target.
    public var selectionChanged: Bool
    /// Whether the earlier selection was put back; `nil` when the selection was not changed,
    /// `false` when nothing was selected before, someone picked another device meanwhile, or
    /// putting it back failed; ``selectionRestoreFailed`` tells the last case apart.
    public var selectionRestored: Bool?
    /// Whether putting the earlier selection back was needed and failed, so Device Hub may still
    /// show the target. The next session tries again.
    public var selectionRestoreFailed: Bool
    /// Whether a selection an earlier session left behind, because it was killed or could not put it
    /// back, was put back first.
    public var leftoverSelectionRestored: Bool
    /// How long the host lock took to take.
    public var lockWaitSeconds: Double
    /// How many Accessibility calls were retried because Device Hub did not answer in time.
    public var accessibilityRetries: Int
    /// Every press attempt in this session, across poses.
    public var pressAttempts: Int
    /// Device Hub's version, when it could be read.
    public var appVersion: String?

    /// Creates an empty report.
    public init(
        window: DeviceHubWindowKind? = nil,
        launched: Bool = false,
        selectionChanged: Bool = false,
        selectionRestored: Bool? = nil,
        leftoverSelectionRestored: Bool = false,
        lockWaitSeconds: Double = 0,
        accessibilityRetries: Int = 0,
        pressAttempts: Int = 0,
        appVersion: String? = nil,
        windowReopened: Bool = false,
        selectionRestoreFailed: Bool = false
    ) {
        self.window = window
        self.launched = launched
        self.selectionChanged = selectionChanged
        self.selectionRestored = selectionRestored
        self.leftoverSelectionRestored = leftoverSelectionRestored
        self.lockWaitSeconds = lockWaitSeconds
        self.accessibilityRetries = accessibilityRetries
        self.pressAttempts = pressAttempts
        self.appVersion = appVersion
        self.windowReopened = windowReopened
        self.selectionRestoreFailed = selectionRestoreFailed
    }
}

/// What one press did.
public struct DeviceHubPressReport: Sendable, Equatable {
    /// How many times the press was sent.
    public let attempts: Int
    /// Whether Device Hub acknowledged the press. `false` when every attempt timed out, in which
    /// case the press may or may not have landed.
    public let confirmedByAccessibility: Bool

    /// Creates a press report.
    public init(attempts: Int, confirmedByAccessibility: Bool) {
        self.attempts = attempts
        self.confirmedByAccessibility = confirmedByAccessibility
    }
}

/// Stable names for why a Device Hub session or a posture change failed. The raw values are part
/// of reports and tool contracts.
public enum DeviceHubFailureKind: String, Sendable, CaseIterable, Hashable {
    /// Not a Mac.
    case unsupportedHost = "unsupported_host"
    /// Outside the Mac's desktop session.
    case desktopSessionMissing = "desktop_session_missing"
    /// macOS Accessibility is not granted.
    case accessibilityNotGranted = "accessibility_not_granted"
    /// Device Hub is not running and could not be started: no copy is installed, or the copy
    /// started did not come up.
    case notRunning = "device_hub_not_running"
    /// The chosen Device Hub path is missing or is not a Device Hub app bundle; see
    /// ``DeviceHubInvalidCopyReason``.
    case invalidCopy = "device_hub_invalid_copy"
    /// Several Device Hub copies are running or installed and none is preferred.
    case multipleCopies = "device_hub_multiple_copies"
    /// Another process held Device Hub past the wait.
    case busy = "device_hub_busy"
    /// No window or sidebar row shows the device.
    case deviceNotShown = "device_hub_device_not_shown"
    /// Two booted simulators share the target's name.
    case nameAmbiguous = "device_hub_name_ambiguous"
    /// Not exactly three pose buttons in order.
    case controlsMissing = "device_hub_controls_missing"
    /// The selection changed under the session twice.
    case selectionChanged = "device_hub_selection_changed"
    /// The time budget ran out, before the session began or during one of its steps, or
    /// Accessibility calls kept timing out.
    case timeout = "device_hub_timeout"
    /// Device Hub answered an Accessibility call with an unexpected error.
    case accessibilityError = "device_hub_accessibility_error"
}

/// Why a Device Hub session failed.
public enum DeviceHubError: Error, Sendable, Equatable, LocalizedError {
    /// The session could not start; see the availability.
    case unavailable(DeviceHubAvailability)
    /// Device Hub was started but did not come up.
    case launchFailed(path: String, reason: String)
    /// Another process held the host lock past the wait.
    case busy(ownerPID: Int32?, waitedSeconds: Double)
    /// No window or sidebar row shows the device.
    case deviceNotShown(reason: String)
    /// Another booted simulator has the target's name, so the window title cannot tell them apart.
    case nameAmbiguous(name: String)
    /// Not exactly three pose buttons, or not in left-to-right order.
    case controlsMissing(found: Int)
    /// Someone changed Device Hub's selection while the session worked, twice.
    case selectionChanged
    /// The time budget ran out during `phase`; `accessibilityTimeouts` counts calls Device Hub did
    /// not answer, `0` when it answered every one.
    case timedOut(phase: String, accessibilityTimeouts: Int)
    /// An Accessibility call failed with `code` (an `AXError`) during `phase`.
    case accessibility(code: Int32, phase: String)

    /// The Device Hub copies a person can choose between, when the error is about which copy to use.
    public var candidates: [DeviceHubApp] {
        guard case .unavailable(let availability) = self else { return [] }
        return availability.candidates
    }

    /// What is wrong with the chosen copy's path when the error is
    /// ``DeviceHubFailureKind/invalidCopy``; `nil` otherwise.
    public var invalidCopyReason: DeviceHubInvalidCopyReason? {
        guard case .unavailable(let availability) = self else { return nil }
        return availability.invalidCopyReason
    }

    /// The stable failure name.
    public var kind: DeviceHubFailureKind {
        switch self {
        case .unavailable(let availability): availability.failureKind ?? .notRunning
        case .launchFailed: .notRunning
        case .busy: .busy
        case .deviceNotShown: .deviceNotShown
        case .nameAmbiguous: .nameAmbiguous
        case .controlsMissing: .controlsMissing
        case .selectionChanged: .selectionChanged
        case .timedOut: .timeout
        case .accessibility: .accessibilityError
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unavailable(let availability):
            switch availability {
            case .unsupportedHost: "Device Hub needs macOS."
            case .noDesktopSession: "This process runs outside the Mac's desktop session, so it cannot reach Device Hub."
            case .accessibilityNotGranted(let host):
                "macOS Accessibility is not granted to \(host.map { "\"\($0)\"" } ?? "the app this process runs in")."
            case .notInstalled: "Device Hub is not running and no copy is installed."
            case .multipleCopies(let apps):
                "Several Device Hub copies were found; choose one: \(apps.map(\.path).joined(separator: ", "))."
            case .chosenCopyInvalid(let path, let reason): "The chosen Device Hub at \(path) cannot be used: \(reason)."
            case .chosenCopyNotRunning(let chosen, let running):
                "The chosen Device Hub at \(chosen.path) is not running, but \(running.map(\.path).joined(separator: ", ")) is; "
                    + "quit it or choose it instead."
            case .running, .launchable: "Device Hub is available."
            }
        case .launchFailed(let path, let reason): "Device Hub at \(path) did not start: \(reason)"
        case .busy(let pid, let waited):
            "Another process\(pid.map { " (pid \($0))" } ?? "") held Device Hub for \(Int(waited))s."
        case .deviceNotShown(let reason): "Device Hub does not show the device: \(reason)"
        case .nameAmbiguous(let name): "Two booted simulators are named \(name)."
        case .controlsMissing(let found): "Device Hub shows \(found) pose buttons for the device, not 3 in order."
        case .selectionChanged: "Device Hub's selection changed while the session worked."
        case .timedOut(let phase, 0): "The time budget for Device Hub ran out during \(phase)."
        case .timedOut(let phase, let timeouts): "Device Hub did not answer during \(phase) (\(timeouts) timed-out calls)."
        case .accessibility(let code, let phase): "Accessibility error \(code) during \(phase)."
        }
    }
}

/// Drives Device Hub's pose controls for one simulator at a time.
public protocol DeviceHubControlling: Sendable {
    /// Whether a session can start now. Sends no Accessibility message and starts nothing.
    func availability() async -> DeviceHubAvailability

    /// This controller with `application`, the path of a Device Hub app bundle, as the copy to use
    /// instead of the automatic pick; `nil` picks automatically.
    func choosing(application: String?) -> any DeviceHubControlling

    /// Takes the host lock, starts Device Hub in the background when it is not running, opens its
    /// main window in the background when it has none, shows `target`'s pose controls, runs `body`, then puts the earlier selection back, also when
    /// `body` throws or the task is cancelled.
    ///
    /// - Parameters:
    ///   - target: The simulator whose pose buttons to show.
    ///   - deadline: When the whole session must end; the restore has its own budget.
    ///   - body: Presses through the controls it is given.
    /// - Throws: ``DeviceHubError``, `CancellationError`, or what `body` throws.
    func withPoseControls<T: Sendable>(
        for target: DeviceHubTarget,
        deadline: Date,
        _ body: @Sendable (any DeviceHubPoseControls) async throws -> T
    ) async throws -> (value: T, report: DeviceHubSessionReport)

    /// Like ``withPoseControls(for:deadline:_:)``, and also hands the session's report to
    /// `sessionEnded` when the session fails, so a caller can tell that the earlier selection was
    /// not put back.
    ///
    /// - Parameters:
    ///   - target: The simulator whose pose buttons to show.
    ///   - deadline: When the whole session must end; the restore has its own budget.
    ///   - sessionEnded: Called once, after the restore, when a session ends, whether it succeeded or
    ///     not. Not called when no session began: Device Hub was unavailable, busy, or did not start,
    ///     or the deadline had passed.
    ///   - body: Presses through the controls it is given.
    func withPoseControls<T: Sendable>(
        for target: DeviceHubTarget,
        deadline: Date,
        sessionEnded: @Sendable (DeviceHubSessionReport) -> Void,
        _ body: @Sendable (any DeviceHubPoseControls) async throws -> T
    ) async throws -> (value: T, report: DeviceHubSessionReport)
}

extension DeviceHubControlling {
    /// For a conformer that reports only sessions that succeed.
    public func withPoseControls<T: Sendable>(
        for target: DeviceHubTarget,
        deadline: Date,
        sessionEnded: @Sendable (DeviceHubSessionReport) -> Void,
        _ body: @Sendable (any DeviceHubPoseControls) async throws -> T
    ) async throws -> (value: T, report: DeviceHubSessionReport) {
        let result = try await withPoseControls(for: target, deadline: deadline, body)
        sessionEnded(result.report)
        return result
    }
}

/// The pose buttons of the device a session shows.
public protocol DeviceHubPoseControls: Sendable {
    /// Checks the target is still the device shown, then presses `pose`. Safe to repeat: a press on
    /// the pose the device is in does nothing.
    ///
    /// - Throws: ``DeviceHubError``. From the first attempt on, the device may have moved.
    func press(_ pose: DeviceHubPose) async throws -> DeviceHubPressReport

    /// Like ``press(_:)``, and calls `onSent` once a press was sent, so a caller can tell a failed
    /// check, after which the device has not moved, from a failure after which it may have.
    /// `onSent` may be called more than once.
    func press(_ pose: DeviceHubPose, onSent: @Sendable () -> Void) async throws -> DeviceHubPressReport
}

extension DeviceHubPoseControls {
    /// For a conformer that cannot tell when a press is sent: counts it as sent from the start.
    public func press(_ pose: DeviceHubPose, onSent: @Sendable () -> Void) async throws -> DeviceHubPressReport {
        onSent()
        return try await press(pose)
    }
}
