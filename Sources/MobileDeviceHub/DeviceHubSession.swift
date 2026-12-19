import Foundation
import Logging
import MobileCore

/// Thrown when a wait for the device to be shown ran out of time with the window answering.
struct NotShown: Error {}

/// How long each step of a session may take, and how often it polls.
struct DeviceHubTiming: Sendable {
    var lockWait: Duration = .seconds(45)
    /// Time left for the work itself, taken off the lock wait when the deadline is near.
    var lockReserve: Duration = .seconds(10)
    var lockPoll: Duration = .milliseconds(100)
    var launch: Duration = .seconds(30)
    var findWindow: Duration = .seconds(30)
    var showDevice: Duration = .seconds(40)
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
    private(set) var pressAttempts = 0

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

    private func phase(_ name: String, _ cap: Duration) -> DeviceHubPhase {
        DeviceHubPhase(name: name, deadline: min(clock.now().addingTimeInterval(cap.timeInterval), deadline))
    }

    private func saveRecord() {
        do {
            try lock.writeOwner(record)
        } catch {
            logger.error("Could not write the Device Hub owner record", metadata: metadata.merging(["error": "\(error)"]) { $1 })
        }
    }

    // MARK: - Leftover selection

    /// Puts back a selection that a killed holder left on its device, only when that device is
    /// still selected and the earlier row still exists. Never fails the session.
    func restoreLeftover(_ leftover: DeviceHubOwnerRecord?) async -> Bool {
        guard let leftover, let previous = leftover.previousSelection else { return false }
        let restorePhase = phase("restore_leftover", timing.restore)
        logger.info("Found a leftover Device Hub owner record", metadata: ["device": "\(leftover.device)"])
        do {
            guard let main = try await reader.mainWindow(phase: restorePhase), main.selectedUDID == leftover.device,
                let row = main.row(previous)
            else {
                logger.debug("Leftover selection already changed; leaving it")
                return false
            }
            try await ax.act(restorePhase) { try await $0.select(row.handle) }
            let restored = try await waitForSelection(of: previous, in: main, phase: restorePhase)
            logger.info("Restored a leftover Device Hub selection", metadata: ["restored": "\(restored)"])
            return restored
        } catch {
            logger.error("Could not restore a leftover Device Hub selection", metadata: ["error": "\(error)"])
            return false
        }
    }

    // MARK: - Showing the device

    /// Finds the window, selects the target in the main window when needed, and waits until the
    /// target's pose buttons are shown.
    func prepare(waitForWindow: Bool) async throws {
        let findPhase = phase("find_window", timing.findWindow)
        logger.debug("Finding the Device Hub window", metadata: metadata)
        var located = try await locateOnce(findPhase)
        while waitForWindow, located == nil || (located?.kind == .main && located?.row(target.udid) == nil) {
            guard clock.now().addingTimeInterval(timing.poll.timeInterval) < findPhase.deadline else { break }
            try await clock.sleep(timing.poll)
            located = try await locateOnce(findPhase)
        }
        guard let located else {
            throw DeviceHubError.deviceNotShown(reason: "no compact window shows the device and the main window is not open")
        }
        guard located.kind == .compact || located.row(target.udid) != nil else {
            throw DeviceHubError.deviceNotShown(reason: "the sidebar does not list the device; it may be hidden, searched, or filtered")
        }
        window = located
        record.window = located.kind.rawValue
        if located.kind == .main, located.selectedUDID != target.udid, let row = located.row(target.udid) {
            previousSelection = located.selectedUDID
            record.previousSelection = previousSelection
            saveRecord()
            logger.info("Selecting the device in Device Hub", metadata: metadata)
            try await ax.act(phase("select", timing.showDevice)) { try await $0.select(row.handle) }
            selectionChanged = true
        } else {
            saveRecord()
        }
        let showPhase = phase("show_device", timing.showDevice)
        do {
            _ = try await waitShown(showPhase)
        } catch is NotShown {
            let timeouts = ax.retryCount
            guard timeouts == 0 else { throw DeviceHubError.timedOut(phase: showPhase.name, accessibilityTimeouts: timeouts) }
            throw DeviceHubError.deviceNotShown(reason: "the window did not show the device after it was selected")
        }
        logger.info("Device Hub shows the device", metadata: metadata.merging(["window": "\(located.kind.rawValue)"]) { $1 })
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
                let since = titleMatchedSince ?? clock.now()
                titleMatchedSince = since
                if clock.now().timeIntervalSince(since) >= timing.controlsSettle.timeInterval {
                    throw DeviceHubError.controlsMissing(found: current.buttons.count)
                }
            } else {
                titleMatchedSince = nil
            }
            guard clock.now().addingTimeInterval(timing.poll.timeInterval) < showPhase.deadline else {
                if titleOK, layout != .valid { throw DeviceHubError.controlsMissing(found: current.buttons.count) }
                throw NotShown()
            }
            try await clock.sleep(timing.poll)
        }
    }

    // MARK: - Pressing

    func press(_ pose: DeviceHubPose) async throws -> DeviceHubPressReport {
        let pressPhase = phase("press", timing.press)
        do {
            return try await pressOnce(pose, phase: pressPhase)
        } catch is StaleElement {
            logger.debug("Pose button went away; reading the window again", metadata: metadata)
            await ax.tree.reset()
            do {
                return try await pressOnce(pose, phase: pressPhase)
            } catch is StaleElement {
                throw DeviceHubError.accessibility(code: AXFailure.invalidElementCode, phase: pressPhase.name)
            }
        }
    }

    private func pressOnce(_ pose: DeviceHubPose, phase pressPhase: DeviceHubPhase) async throws -> DeviceHubPressReport {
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
        let button = current.buttons[pose.rawValue].handle
        var attempts = 0
        logger.info("Pressing a Device Hub pose button", metadata: metadata.merging(["pose": "\(pose)"]) { $1 })
        while true {
            try Task.checkCancellation()
            attempts += 1
            pressAttempts += 1
            do {
                try await ax.tree.press(button)
                logger.info("Pressed a Device Hub pose button", metadata: metadata.merging(["attempts": "\(attempts)"]) { $1 })
                return DeviceHubPressReport(attempts: attempts, confirmedByAccessibility: true)
            } catch let failure as AXFailure {
                switch failure {
                case .cannotComplete:
                    guard attempts < timing.pressAttempts else {
                        logger.info(
                            "Device Hub did not acknowledge the press", metadata: metadata.merging(["attempts": "\(attempts)"]) { $1 })
                        return DeviceHubPressReport(attempts: attempts, confirmedByAccessibility: false)
                    }
                    try await clock.sleep(timing.poll)
                case .invalidElement:
                    throw StaleElement()
                case .apiDisabled:
                    throw DeviceHubError.unavailable(.accessibilityNotGranted(hostApp: ax.hostApp()))
                case .other(let code):
                    logger.error("Pose button press failed", metadata: metadata.merging(["ax_error": "\(code)"]) { $1 })
                    throw DeviceHubError.accessibility(code: code, phase: pressPhase.name)
                }
            }
        }
    }

    private func isShowingTarget(_ current: DeviceHubWindow) -> Bool {
        DeviceHubWindowReader.titleMatches(current.title, name: target.name)
            && (current.kind == .compact || current.selectedUDID == target.udid)
    }

    // MARK: - Restore

    /// Selects the earlier device again when the target is still selected. `nil` when the selection
    /// was not changed; `false` when nothing was selected before, someone picked another device
    /// meanwhile, or the restore failed.
    func restore() async -> Bool? {
        guard selectionChanged, let window else { return nil }
        guard let previous = previousSelection else {
            logger.info("Nothing was selected before; leaving the device selected", metadata: metadata)
            return false
        }
        let restorePhase = DeviceHubPhase(name: "restore", deadline: clock.now().addingTimeInterval(timing.restore.timeInterval))
        logger.debug("Restoring the Device Hub selection", metadata: metadata)
        do {
            let current = try await refreshOrLocateMain(window, phase: restorePhase)
            guard current.selectedUDID == target.udid else {
                logger.info("Device Hub selection changed meanwhile; leaving it", metadata: metadata)
                return false
            }
            guard let row = current.row(previous) else { return false }
            try await ax.act(restorePhase) { try await $0.select(row.handle) }
            let restored = try await waitForSelection(of: previous, in: current, phase: restorePhase)
            logger.info("Restored the Device Hub selection", metadata: metadata.merging(["restored": "\(restored)"]) { $1 })
            return restored
        } catch {
            logger.error("Could not restore the Device Hub selection", metadata: metadata.merging(["error": "\(error)"]) { $1 })
            return false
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
