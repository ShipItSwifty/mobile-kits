import Foundation
import Logging
import MobileCore

/// Thrown when a wait for the device to be shown gave up with the window answering.
struct NotShown: Error {}

/// How putting the earlier selection back ended.
enum SelectionRestore: Sendable, Equatable {
    /// The selection was not changed.
    case unchanged
    case restored
    /// Nothing was selected before, so there is nothing to put back.
    case nothingBefore
    /// Someone picked another device meanwhile.
    case leftAlone
    /// The target is, or may still be, selected.
    case failed

    /// What the session report says; see ``DeviceHubSessionReport/selectionRestored``.
    var reported: Bool? {
        switch self {
        case .unchanged: nil
        case .restored: true
        case .nothingBefore, .leftAlone, .failed: false
        }
    }
}

/// How long each step of a session may take, and how often it polls.
///
/// ``findWindow``, ``runningGrace``, ``reopenWindow``, ``showDevice`` and ``press`` bound only how long Device Hub may
/// keep answering without showing what is expected. While it does not answer, a step goes on until
/// the session's deadline, because the first use of a device can keep Device Hub busy for most of a
/// minute.
struct DeviceHubTiming: Sendable {
    var lockWait: Duration = .seconds(45)
    /// Time left for the work itself, taken off the lock wait when the deadline is near.
    var lockReserve: Duration = .seconds(10)
    var lockPoll: Duration = .milliseconds(100)
    var launch: Duration = .seconds(60)
    var findWindow: Duration = .seconds(60)
    /// How long a Device Hub that was already running may take to show a window and list the device:
    /// it may have been started a moment ago, or not have noticed a new simulator yet.
    var runningGrace: Duration = .seconds(8)
    /// How long a window asked for from the menu may take to open and list the device.
    var reopenWindow: Duration = .seconds(20)
    var showDevice: Duration = .seconds(60)
    /// How long the title may match while the pose buttons are wrong before giving up.
    var controlsSettle: Duration = .seconds(5)
    var press: Duration = .seconds(15)
    /// The restore's own budget, outside the session deadline.
    var restore: Duration = .seconds(8)
    var poll: Duration = .milliseconds(250)
    var pressAttempts = 4
}

/// One session's state: the window used, the selection it changed, and its presses.
///
/// Every check reads the window again, because Device Hub swaps its detail view while it changes
/// device, and only the window title says whose pose buttons are on screen.
actor DeviceHubSession: DeviceHubPoseControls {
    let target: DeviceHubTarget
    let reader: DeviceHubWindowReader
    let ax: AccessibilityCaller
    let clock: AutomationClock
    let timing: DeviceHubTiming
    let deadline: Date
    let lock: DeviceHubLock
    private var record: DeviceHubOwnerRecord
    private let logger = Logger.forType(DeviceHubSession.self)

    private(set) var window: DeviceHubWindow?
    private(set) var previousSelection: String?
    private(set) var selectionChanged = false
    private(set) var windowReopened = false
    private(set) var pressAttempts = 0
    /// A leftover selection not put back yet, because no main window was open or Device Hub failed.
    private var pendingLeftover: DeviceHubOwnerRecord?
    /// A leftover whose earlier selection this session puts back at its end.
    private var adoptedLeftover: DeviceHubOwnerRecord?

    init(
        target: DeviceHubTarget,
        ax: AccessibilityCaller,
        clock: AutomationClock,
        timing: DeviceHubTiming,
        deadline: Date,
        lock: DeviceHubLock,
        record: DeviceHubOwnerRecord
    ) {
        self.target = target
        self.reader = DeviceHubWindowReader(ax: ax)
        self.ax = ax
        self.clock = clock
        self.timing = timing
        self.deadline = deadline
        self.lock = lock
        self.record = record
    }

    private var metadata: Logger.Metadata { ["device": "\(target.udid)"] }

    /// A step that ends at the session's deadline, or earlier once Device Hub has answered for
    /// `patience` without showing what the step waits for.
    private func phase(_ name: String, _ patience: Duration) -> DeviceHubPhase {
        DeviceHubPhase(name: name, deadline: deadline, started: clock.now(), patience: patience)
    }

    /// Whether `phase` may poll once more. Throws when the session's deadline is what ends it.
    private func canPollAgain(_ phase: DeviceHubPhase) throws -> Bool {
        let next = clock.now().addingTimeInterval(timing.poll.timeInterval)
        guard next < phase.deadline else { throw timedOut(phase) }
        guard let patience = phase.patience else { return true }
        let since = max(phase.started, ax.lastUnanswered ?? .distantPast)
        return next < since.addingTimeInterval(patience.timeInterval)
    }

    private func timedOut(_ phase: DeviceHubPhase) -> DeviceHubError {
        logger.error("Out of time", metadata: metadata.merging(["phase": "\(phase.name)", "ax_timeouts": "\(ax.retryCount)"]) { $1 })
        return .timedOut(phase: phase.name, accessibilityTimeouts: ax.retryCount)
    }

    /// Writes the owner record. While a leftover is pending, the record names the leftover's device
    /// and selection under this process, so a session that is killed does not lose them.
    func saveRecord() {
        var current = record
        if let pendingLeftover {
            current.device = pendingLeftover.device
            current.window = pendingLeftover.window
            current.previousSelection = pendingLeftover.previousSelection
        }
        do {
            try lock.writeOwner(current)
        } catch {
            logger.error("Could not write the Device Hub owner record", metadata: metadata.merging(["error": "\(error)"]) { $1 })
        }
    }

    // MARK: - Leftover selection

    /// Puts back a selection that an earlier holder left on its device, only when that device is
    /// still selected and the earlier row still exists. Never fails the session; a leftover that
    /// could not be put back stays pending.
    func restoreLeftover(_ leftover: DeviceHubOwnerRecord?) async -> Bool {
        guard let leftover, let previous = leftover.previousSelection else { return false }
        let restoreDeadline = min(clock.now().addingTimeInterval(timing.restore.timeInterval), deadline)
        let restorePhase = DeviceHubPhase(name: "restore_leftover", deadline: restoreDeadline)
        pendingLeftover = leftover
        logger.info("Found a leftover Device Hub owner record", metadata: ["device": "\(leftover.device)"])
        do {
            guard let main = try await reader.mainWindow(phase: restorePhase) else {
                logger.debug("No main window; the leftover selection stays pending")
                return false
            }
            guard main.selectedUDID == leftover.device, let row = main.row(previous) else {
                logger.debug("Leftover selection already changed; leaving it")
                pendingLeftover = nil
                return false
            }
            try await ax.act(restorePhase) { try await $0.select(row.handle) }
            let restored = try await waitForSelection(of: previous, in: main, phase: restorePhase)
            if restored { pendingLeftover = nil }
            logger.info("Restored a leftover Device Hub selection", metadata: ["restored": "\(restored)"])
            return restored
        } catch {
            logger.error("Could not restore a leftover Device Hub selection", metadata: ["error": "\(error)"])
            return false
        }
    }

    // MARK: - Showing the device

    /// Finds the window, opening one when Device Hub runs without its main window, selects the
    /// target in the main window when needed, and waits until the target's pose buttons are shown.
    func prepare(launched: Bool) async throws {
        var findPhase = phase("find_window", launched ? timing.findWindow : timing.runningGrace)
        logger.debug("Finding the Device Hub window", metadata: metadata)
        var located = try await locateListing(findPhase)
        if located == nil {
            windowReopened = try await openMainWindow(findPhase)
            if windowReopened {
                findPhase = phase("reopen_window", timing.reopenWindow)
                located = try await locateListing(findPhase)
            }
        }
        guard let located else {
            throw DeviceHubError.deviceNotShown(reason: "no compact window shows the device and no main window with a sidebar is open")
        }
        guard located.kind == .compact || located.row(target.udid) != nil else {
            throw DeviceHubError.deviceNotShown(reason: "the sidebar does not list the device; it may be hidden, searched, or filtered")
        }
        guard clock.now() < deadline else { throw timedOut(findPhase) }
        window = located
        record.window = located.kind.rawValue
        let earlier = earlierSelection(in: located)
        if located.kind == .main, located.selectedUDID != target.udid, let row = located.row(target.udid) {
            previousSelection = earlier
            record.previousSelection = earlier
            saveRecord()
            logger.info("Selecting the device in Device Hub", metadata: metadata)
            // Set first: a selection Device Hub did not acknowledge may still have landed.
            selectionChanged = true
            try await selectTarget(row, phase: phase("select", timing.showDevice))
        } else {
            if located.kind == .main, earlier != target.udid {
                previousSelection = earlier
                record.previousSelection = earlier
                selectionChanged = true
            }
            saveRecord()
        }
        let showPhase = phase("show_device", timing.showDevice)
        do {
            _ = try await waitShown(showPhase)
        } catch is NotShown {
            throw DeviceHubError.deviceNotShown(reason: "the window did not show the device after it was selected")
        }
        logger.info("Device Hub shows the device", metadata: metadata.merging(["window": "\(located.kind.rawValue)"]) { $1 })
    }

    /// Polls until a window shows or lists the target. Once Device Hub has answered for the phase's
    /// patience, returns what there is: a main window that does not list the target, or `nil`.
    private func locateListing(_ findPhase: DeviceHubPhase) async throws -> DeviceHubWindow? {
        while true {
            let located = try await locateOnce(findPhase)
            if let located, located.kind == .compact || located.row(target.udid) != nil { return located }
            guard try canPollAgain(findPhase) else { return located }
            try await clock.sleep(timing.poll)
        }
    }

    /// Selects the target's row, found again once when the sidebar was rebuilt meanwhile.
    private func selectTarget(_ row: DeviceHubRow, phase selectPhase: DeviceHubPhase) async throws {
        do {
            try await ax.act(selectPhase) { try await $0.select(row.handle) }
        } catch is StaleElement {
            logger.debug("The sidebar row went away; reading the window again", metadata: metadata)
            await ax.tree.reset()
            guard let located = try await locateOnce(selectPhase), let again = located.row(target.udid) else {
                throw DeviceHubError.deviceNotShown(reason: "the sidebar stopped listing the device")
            }
            window = located
            do {
                try await ax.act(selectPhase) { try await $0.select(again.handle) }
            } catch is StaleElement {
                throw DeviceHubError.accessibility(code: AXFailure.invalidElementCode, phase: selectPhase.name)
            }
        }
    }

    /// The selection to put back after the session: what the main window shows, or, when that is a
    /// leftover this session could not put back, the selection from before the leftover.
    private func earlierSelection(in located: DeviceHubWindow) -> String? {
        guard located.kind == .main else { return nil }
        let pending = pendingLeftover
        pendingLeftover = nil
        guard let pending, located.selectedUDID == pending.device, let previous = pending.previousSelection,
            located.row(previous) != nil
        else { return located.selectedUDID }
        adoptedLeftover = pending
        return previous
    }

    /// Opens a main window with Device Hub's own menu item, which works in the background and leaves
    /// the front app and keyboard focus alone. `false`, with nothing pressed, when a main window is
    /// open with its sidebar hidden or the menu item was not found.
    private func openMainWindow(_ openPhase: DeviceHubPhase) async throws -> Bool {
        do {
            guard try await !reader.hasMainWindow(phase: openPhase) else {
                logger.info("The Device Hub main window has no sidebar", metadata: metadata)
                return false
            }
            guard let item = try await reader.newWindowItem(phase: openPhase) else {
                logger.info("Device Hub has no recognized menu item to open its window", metadata: metadata)
                return false
            }
            guard clock.now() < deadline else { throw timedOut(openPhase) }
            logger.info("Opening the Device Hub main window in the background", metadata: metadata)
            try await ax.tree.press(item)
            return true
        } catch AXFailure.cannotComplete {
            // Not sent again: the window may still open, and a second press would open another.
            logger.info("Device Hub did not acknowledge opening its window", metadata: metadata)
            return true
        } catch AXFailure.apiDisabled {
            throw DeviceHubError.unavailable(.accessibilityNotGranted(hostApp: ax.hostApp()))
        } catch let failure as AXFailure {
            logger.error("Could not open the Device Hub main window", metadata: metadata.merging(["error": "\(failure)"]) { $1 })
            return false
        } catch is StaleElement {
            logger.error("The Device Hub menu changed while it was read", metadata: metadata)
            return false
        }
    }

    /// Polls until, on two reads in a row, the target is selected (main window), the title names
    /// it, and three pose buttons are in order.
    private func waitShown(_ showPhase: DeviceHubPhase) async throws -> DeviceHubWindow {
        var consecutive = 0
        var titleMatchedSince: Date?
        while true {
            let current = try await refresh(showPhase)
            let titleOK = DeviceHubWindowReader.titleMatches(current.title, name: target.name)
            let selectedOK = current.kind == .compact || current.selectedUDID == target.udid
            let layout = DeviceHubWindowReader.layout(of: current.buttons)
            if titleOK, selectedOK, layout == .valid {
                consecutive += 1
                if consecutive >= 2 {
                    window = current
                    return current
                }
            } else {
                consecutive = 0
            }
            if titleOK, layout != .valid {
                let since = max(titleMatchedSince ?? clock.now(), ax.lastUnanswered ?? .distantPast)
                titleMatchedSince = since
                if clock.now().timeIntervalSince(since) >= timing.controlsSettle.timeInterval {
                    throw DeviceHubError.controlsMissing(found: current.buttons.count)
                }
            } else {
                titleMatchedSince = nil
            }
            guard try canPollAgain(showPhase) || consecutive > 0 else { throw NotShown() }
            try await clock.sleep(timing.poll)
        }
    }

    // MARK: - Pressing

    func press(_ pose: DeviceHubPose) async throws -> DeviceHubPressReport {
        try await press(pose, onSent: {})
    }

    func press(_ pose: DeviceHubPose, onSent: @Sendable () -> Void) async throws -> DeviceHubPressReport {
        let pressPhase = phase("press", timing.press)
        do {
            return try await pressOnce(pose, phase: pressPhase, onSent: onSent)
        } catch is StaleElement {
            logger.debug("Pose button went away; reading the window again", metadata: metadata)
            await ax.tree.reset()
            do {
                return try await pressOnce(pose, phase: pressPhase, onSent: onSent)
            } catch is StaleElement {
                throw DeviceHubError.accessibility(code: AXFailure.invalidElementCode, phase: pressPhase.name)
            }
        }
    }

    private func pressOnce(
        _ pose: DeviceHubPose, phase pressPhase: DeviceHubPhase, onSent: @Sendable () -> Void
    ) async throws -> DeviceHubPressReport {
        var current = try await refresh(pressPhase)
        if !isShowingTarget(current) {
            logger.info("Device Hub shows another device; selecting the target again", metadata: metadata)
            if current.kind == .main, let row = current.row(target.udid) {
                try await ax.act(pressPhase) { try await $0.select(row.handle) }
            }
            do {
                current = try await waitShown(pressPhase)
                current = try await refresh(pressPhase)
            } catch is NotShown {
                logger.error("Device Hub selection changed twice", metadata: metadata)
                throw DeviceHubError.selectionChanged
            }
            guard isShowingTarget(current) else {
                logger.error("Device Hub selection changed twice", metadata: metadata)
                throw DeviceHubError.selectionChanged
            }
        }
        guard DeviceHubWindowReader.layout(of: current.buttons) == .valid else {
            throw DeviceHubError.controlsMissing(found: current.buttons.count)
        }
        guard clock.now() < deadline else { throw timedOut(pressPhase) }
        let button = current.buttons[pose.rawValue].handle
        var attempts = 0
        logger.info("Pressing a Device Hub pose button", metadata: metadata.merging(["pose": "\(pose)"]) { $1 })
        while true {
            try Task.checkCancellation()
            attempts += 1
            pressAttempts += 1
            do {
                try await ax.tree.press(button)
                onSent()
                logger.info("Pressed a Device Hub pose button", metadata: metadata.merging(["attempts": "\(attempts)"]) { $1 })
                return DeviceHubPressReport(attempts: attempts, confirmedByAccessibility: true)
            } catch let failure as AXFailure {
                switch failure {
                case .cannotComplete:
                    onSent()
                    guard attempts < timing.pressAttempts, try await waitToPressAgain() else {
                        logger.info(
                            "Device Hub did not acknowledge the press", metadata: metadata.merging(["attempts": "\(attempts)"]) { $1 })
                        return DeviceHubPressReport(attempts: attempts, confirmedByAccessibility: false)
                    }
                case .invalidElement:
                    throw StaleElement()
                case .apiDisabled:
                    throw DeviceHubError.unavailable(.accessibilityNotGranted(hostApp: ax.hostApp()))
                case .other(let code):
                    onSent()
                    logger.error("Pose button press failed", metadata: metadata.merging(["ax_error": "\(code)"]) { $1 })
                    throw DeviceHubError.accessibility(code: code, phase: pressPhase.name)
                }
            }
        }
    }

    /// Waits before an unacknowledged press is repeated. `false` when the session's deadline leaves no
    /// time for another, checked again after the wait because a busy machine can stretch it.
    private func waitToPressAgain() async throws -> Bool {
        guard clock.now().addingTimeInterval(timing.poll.timeInterval) < deadline else { return false }
        try await clock.sleep(timing.poll)
        return clock.now() < deadline
    }

    private func isShowingTarget(_ current: DeviceHubWindow) -> Bool {
        DeviceHubWindowReader.titleMatches(current.title, name: target.name)
            && (current.kind == .compact || current.selectedUDID == target.udid)
    }

    // MARK: - Restore

    /// The record the next holder needs: this session's when it left the target selected, or a
    /// leftover that is still pending. `nil` when there is nothing to put back.
    func recordToKeep(after restore: SelectionRestore) -> DeviceHubOwnerRecord? {
        restore == .failed ? record : pendingLeftover
    }

    /// Selects the earlier device again when the target is still selected.
    func restore() async -> SelectionRestore {
        guard selectionChanged, let window else { return .unchanged }
        guard let previous = previousSelection else {
            logger.info("Nothing was selected before; leaving the device selected", metadata: metadata)
            return .nothingBefore
        }
        let restorePhase = DeviceHubPhase(name: "restore", deadline: clock.now().addingTimeInterval(timing.restore.timeInterval))
        logger.debug("Restoring the Device Hub selection", metadata: metadata)
        do {
            let current = try await refreshOrLocateMain(window, phase: restorePhase)
            guard current.selectedUDID != previous else { return .restored }
            // A leftover's device can still be selected when selecting the target never landed.
            let isOurs = current.selectedUDID == target.udid || (adoptedLeftover != nil && current.selectedUDID == adoptedLeftover?.device)
            guard isOurs else {
                logger.info("Device Hub selection changed meanwhile; leaving it", metadata: metadata)
                return .leftAlone
            }
            guard let row = current.row(previous) else {
                logger.info("The earlier device is not listed; the selection was not put back", metadata: metadata)
                return .failed
            }
            try await ax.act(restorePhase) { try await $0.select(row.handle) }
            let restored = try await waitForSelection(of: previous, in: current, phase: restorePhase)
            logger.info("Restored the Device Hub selection", metadata: metadata.merging(["restored": "\(restored)"]) { $1 })
            return restored ? .restored : .failed
        } catch {
            logger.error("Could not restore the Device Hub selection", metadata: metadata.merging(["error": "\(error)"]) { $1 })
            return .failed
        }
    }

    private func waitForSelection(of udid: String, in window: DeviceHubWindow, phase waitPhase: DeviceHubPhase) async throws -> Bool {
        while true {
            let current = try await refreshOrLocateMain(window, phase: waitPhase)
            if current.selectedUDID == udid { return true }
            guard clock.now().addingTimeInterval(timing.poll.timeInterval) < waitPhase.deadline else { return false }
            try await clock.sleep(timing.poll)
        }
    }

    // MARK: - Reading

    private func locateOnce(_ findPhase: DeviceHubPhase) async throws -> DeviceHubWindow? {
        do {
            return try await reader.locate(target, phase: findPhase)
        } catch is StaleElement {
            await ax.tree.reset()
            do {
                return try await reader.locate(target, phase: findPhase)
            } catch is StaleElement {
                throw DeviceHubError.accessibility(code: AXFailure.invalidElementCode, phase: findPhase.name)
            }
        }
    }

    /// The current window read again; a vanished window is found again once.
    private func refresh(_ readPhase: DeviceHubPhase) async throws -> DeviceHubWindow {
        guard let window else { throw DeviceHubError.deviceNotShown(reason: "no window was found") }
        do {
            return try await reader.reread(window, phase: readPhase)
        } catch is StaleElement {
            await ax.tree.reset()
            guard let located = try await locateOnce(readPhase), located.kind == window.kind else {
                throw DeviceHubError.deviceNotShown(reason: "the window showing the device closed")
            }
            self.window = located
            do {
                return try await reader.reread(located, phase: readPhase)
            } catch is StaleElement {
                throw DeviceHubError.accessibility(code: AXFailure.invalidElementCode, phase: readPhase.name)
            }
        }
    }

    private func refreshOrLocateMain(_ window: DeviceHubWindow, phase readPhase: DeviceHubPhase) async throws -> DeviceHubWindow {
        do {
            return try await reader.reread(window, phase: readPhase)
        } catch is StaleElement {
            await ax.tree.reset()
            guard let main = try await reader.mainWindow(phase: readPhase) else {
                throw DeviceHubError.deviceNotShown(reason: "the main window closed")
            }
            return main
        }
    }
}
