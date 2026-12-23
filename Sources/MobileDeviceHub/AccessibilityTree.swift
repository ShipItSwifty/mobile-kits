import Foundation
import MobileCore
import Synchronization

/// An element of Device Hub's Accessibility tree, valid until the tree is reset. `AXUIElement` is not
/// `Sendable`, so the system tree keeps the real elements in a table it owns and hands these out.
struct AXHandle: Sendable, Hashable {
    let id: Int
}

/// How an Accessibility call failed.
enum AXFailure: Error, Sendable, Equatable {
    /// `kAXErrorCannotComplete`: the app did not answer inside the messaging timeout.
    case cannotComplete
    /// `kAXErrorInvalidUIElement`: the element is gone; find it again from the window.
    case invalidElement
    /// `kAXErrorAPIDisabled`: Accessibility is not granted.
    case apiDisabled
    /// Any other `AXError`, by its raw value.
    case other(Int32)

    /// `kAXErrorInvalidUIElement`.
    static let invalidElementCode: Int32 = -25_202
}

/// The attributes the Device Hub reader uses.
enum AXAttribute: String, Sendable {
    case role = "AXRole"
    case subrole = "AXSubrole"
    case identifier = "AXIdentifier"
    case title = "AXTitle"
    case description = "AXDescription"
    case selected = "AXSelected"
}

/// The part of the Accessibility API the Device Hub session uses, for one application.
///
/// Reads answer `nil` for an attribute the element does not have (`kAXErrorNoValue`,
/// `kAXErrorAttributeUnsupported`) and throw ``AXFailure`` for anything else.
protocol AccessibilityTree: Sendable {
    /// The application's menu bar, when it has one.
    func menuBar() async throws -> AXHandle?
    /// The application's windows.
    func windows() async throws -> [AXHandle]
    /// An element's children.
    func children(of element: AXHandle) async throws -> [AXHandle]
    /// An outline's rows (`AXRows`), or its children when it has no rows attribute.
    func rows(of outline: AXHandle) async throws -> [AXHandle]
    /// A string attribute.
    func string(_ attribute: AXAttribute, of element: AXHandle) async throws -> String?
    /// A Boolean attribute.
    func bool(_ attribute: AXAttribute, of element: AXHandle) async throws -> Bool?
    /// The element's left edge on screen.
    func minX(of element: AXHandle) async throws -> Double?
    /// Sets `AXSelected` on a row.
    func select(_ row: AXHandle) async throws
    /// Performs `AXPress` on a button or a menu item.
    func press(_ button: AXHandle) async throws
    /// Forgets every handle handed out so far.
    func reset() async
}

/// Opens the Accessibility tree of a running application.
protocol AccessibilityConnecting: Sendable {
    /// The tree of the process `pid`.
    func tree(forProcess pid: Int32) async -> any AccessibilityTree
}

/// A named step of a session and how long it may take.
struct DeviceHubPhase: Sendable {
    let name: String
    /// When the step must be done by, whatever Device Hub does.
    let deadline: Date
    /// When the step began.
    var started: Date = .distantPast
    /// How long Device Hub may keep answering without showing what the step waits for. Counted from
    /// the last call it did not answer, so a Device Hub that is still busy is waited for until
    /// ``deadline``.
    var patience: Duration?
}

/// Thrown inside the session when an element went away; the step is redone once from the window.
struct StaleElement: Error {}

/// Calls the tree with the retry policy: nothing is called once the phase's deadline has passed; a
/// call Device Hub did not answer in time is retried every `retryInterval` until then; a vanished
/// element is reported as ``StaleElement``; revoked permission ends the session; any other error
/// makes a read absent and fails an action.
final class AccessibilityCaller: Sendable {
    let tree: any AccessibilityTree
    let clock: AutomationClock
    let retryInterval: Duration
    let hostApp: @Sendable () -> String?
    private let retries = Mutex<(count: Int, last: Date?)>((0, nil))

    init(tree: any AccessibilityTree, clock: AutomationClock, retryInterval: Duration, hostApp: @escaping @Sendable () -> String?) {
        self.tree = tree
        self.clock = clock
        self.retryInterval = retryInterval
        self.hostApp = hostApp
    }

    /// How many calls were retried so far.
    var retryCount: Int { retries.withLock { $0.count } }

    /// When Device Hub last failed to answer a call in time.
    var lastUnanswered: Date? { retries.withLock { $0.last } }

    /// A read: absent on an unexpected error.
    func read<T: Sendable>(_ phase: DeviceHubPhase, _ call: @Sendable (any AccessibilityTree) async throws -> T?) async throws -> T? {
        while true {
            try Task.checkCancellation()
            try checkDeadline(phase)
            do {
                return try await call(tree)
            } catch let failure as AXFailure {
                switch failure {
                case .cannotComplete: try await waitToRetry(phase)
                case .invalidElement: throw StaleElement()
                case .apiDisabled: throw DeviceHubError.unavailable(.accessibilityNotGranted(hostApp: hostApp()))
                case .other: return nil
                }
            }
        }
    }

    /// A list read: empty on an unexpected error.
    func list(_ phase: DeviceHubPhase, _ call: @Sendable (any AccessibilityTree) async throws -> [AXHandle]) async throws -> [AXHandle] {
        try await read(phase, call) ?? []
    }

    /// An action that is not a press: fails on an unexpected error.
    func act(_ phase: DeviceHubPhase, _ call: @Sendable (any AccessibilityTree) async throws -> Void) async throws {
        while true {
            try Task.checkCancellation()
            try checkDeadline(phase)
            do {
                return try await call(tree)
            } catch let failure as AXFailure {
                switch failure {
                case .cannotComplete: try await waitToRetry(phase)
                case .invalidElement: throw StaleElement()
                case .apiDisabled: throw DeviceHubError.unavailable(.accessibilityNotGranted(hostApp: hostApp()))
                case .other(let code): throw DeviceHubError.accessibility(code: code, phase: phase.name)
                }
            }
        }
    }

    private func checkDeadline(_ phase: DeviceHubPhase) throws {
        guard clock.now() < phase.deadline else {
            throw DeviceHubError.timedOut(phase: phase.name, accessibilityTimeouts: retryCount)
        }
    }

    /// Counts a retry, then sleeps, or throws ``DeviceHubError/timedOut(phase:accessibilityTimeouts:)``
    /// when the phase has no time left for another try.
    private func waitToRetry(_ phase: DeviceHubPhase) async throws {
        let now = clock.now()
        let count = retries.withLock { value -> Int in
            value = (value.count + 1, now)
            return value.count
        }
        guard now.addingTimeInterval(retryInterval.timeInterval) < phase.deadline else {
            throw DeviceHubError.timedOut(phase: phase.name, accessibilityTimeouts: count)
        }
        try await clock.sleep(retryInterval)
    }
}
