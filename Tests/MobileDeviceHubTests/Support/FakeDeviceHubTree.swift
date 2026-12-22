import Foundation
import MobileCore
import Synchronization

@testable import MobileDeviceHub

/// A Device Hub whose Accessibility tree mirrors the recorded layout: a main window with a sidebar
/// outline, a toolbar, and an action bar whose pose buttons belong to the selected device; and
/// compact windows that show one device without a sidebar.
///
/// The action bar is built from the selection at the moment its children are read, and the title
/// at the moment it is read, as Device Hub swaps its detail view.
final class FakeDeviceHubTree: AccessibilityTree {
    struct Device: Sendable {
        let udid: String
        let name: String
        var foldable = true
    }

    struct Model: Sendable {
        var devices: [Device]
        var selected: String?
        var mainWindowOpen = true
        var sidebarHidden = false
        /// UDIDs left out of the sidebar, as a search or filter would.
        var hiddenRows: Set<String> = []
        /// UDIDs with a compact window open.
        var compact: [String] = []
        /// A main window title shown whatever is selected.
        var titleOverride: String?
        var descriptions = ["Closed", "Partially Open", "Open"]
        var buttonXs: [Double] = [1164, 1198, 1232]
        /// The number of pose buttons a foldable shows.
        var poseButtonCount = 3
        /// Failures thrown by the next calls of any kind, one per call.
        var failures: [AXFailure] = []
        var pressFailures: [AXFailure] = []
        var selectFailures: [AXFailure] = []
        /// When true, `select` is recorded but changes nothing.
        var ignoresSelect = false
        /// When a main window that is not open yet opens by itself, as while Device Hub starts.
        var mainWindowOpensAt: Date?
        /// When the hidden rows are listed, as after a new simulator booted.
        var rowsAppearAt: Date?
        /// The File menu's items; "New Window" opens the main window when pressed.
        var fileMenu = ["New Simulator", "New Window", "Close"]
        /// When false, "New Window" is recorded but opens nothing.
        var newWindowOpens = true
        var newWindowFailures: [AXFailure] = []
        /// Whether the next selection lands but is answered with a timeout.
        var selectUnacknowledged = false
        /// How long Device Hub does not answer after the next selection.
        var hangAfterSelect: TimeInterval = 0
        /// How long the title stays on "Loading…" after a selection, with every call answered.
        var loadingAfterSelect: TimeInterval = 0
        var hungUntil: Date?
        var loadingUntil: Date?
        /// Applied after every press.
        var selectionAfterPress: String?

        var menuPresses: [String] = []
        var presses: [(udid: String, index: Int)] = []
        var selects: [String] = []
        var resets = 0
        var calls = 0
    }

    enum Node: Hashable {
        case menuBar
        case menuBarItem
        case menu
        case menuItem(String)
        case mainWindow
        case compactWindow(String)
        case group
        case outline
        case row(String)
        case cell(String)
        case toolbar
        case decoy
        case actionBar(String?)
        case home
        case pose(String, Int)
    }

    static let mainIdentifier = "com.apple.dt.DeviceKit.DeviceManagementWindow-AppWindow-1"
    static let poseIdentifier = "com.apple.dt.coredevicepop.actionbar.control.v68.poses"

    private let state: Mutex<(model: Model, nodes: [Int: Node], next: Int)>

    private let clock: SteppedClock

    init(_ model: Model, clock: SteppedClock = SteppedClock()) {
        self.clock = clock
        state = Mutex((model, [:], 0))
    }

    var model: Model { state.withLock { $0.model } }

    func update(_ change: (inout Model) -> Void) {
        state.withLock { change(&$0.model) }
    }

    static func title(_ name: String) -> String {
        "\(name) \u{2013} iOS 27.3"
    }

    // MARK: - AccessibilityTree

    func menuBar() async throws -> AXHandle? {
        try call { state in Self.handle(for: .menuBar, in: &state) }
    }

    func windows() async throws -> [AXHandle] {
        try call { state in
            var nodes: [Node] = state.model.mainWindowOpen ? [.mainWindow] : []
            nodes += state.model.compact.map { .compactWindow($0) }
            return nodes.map { Self.handle(for: $0, in: &state) }
        }
    }

    func children(of element: AXHandle) async throws -> [AXHandle] {
        try call { state in
            let node = try Self.node(element, in: state)
            let children: [Node]
            switch node {
            case .menuBar: children = [.menuBarItem]
            case .menuBarItem: children = [.menu]
            case .menu: children = state.model.fileMenu.map { .menuItem($0) }
            case .menuItem: children = []
            case .mainWindow: children = [.group, .toolbar]
            case .group: children = (state.model.sidebarHidden ? [] : [.outline]) + [.actionBar(state.model.selected)]
            case .outline: children = Self.rowNodes(state.model)
            case .row(let udid): children = [.cell(udid)]
            case .toolbar: children = [.decoy]
            case .compactWindow(let udid): children = [.actionBar(udid)]
            case .actionBar(let udid):
                let foldable = state.model.devices.first { $0.udid == udid }?.foldable ?? false
                let count = foldable ? state.model.poseButtonCount : 0
                children = [.home] + (0..<count).map { .pose(udid ?? "", $0) }
            case .cell, .decoy, .home, .pose: children = []
            }
            return children.map { Self.handle(for: $0, in: &state) }
        }
    }

    func rows(of outline: AXHandle) async throws -> [AXHandle] {
        try call { state in
            _ = try Self.node(outline, in: state)
            return Self.rowNodes(state.model).map { Self.handle(for: $0, in: &state) }
        }
    }

    func string(_ attribute: AXAttribute, of element: AXHandle) async throws -> String? {
        try call { state in
            let node = try Self.node(element, in: state)
            switch attribute {
            case .role: return Self.role(node)
            case .identifier: return Self.identifier(node)
            case .title: return Self.title(of: node, model: state.model)
            case .description:
                guard case .pose(_, let index) = node else { return nil }
                return state.model.descriptions[index % state.model.descriptions.count]
            case .subrole, .selected: return nil
            }
        }
    }

    func bool(_ attribute: AXAttribute, of element: AXHandle) async throws -> Bool? {
        try call { state in
            guard case .row(let udid) = try Self.node(element, in: state), attribute == .selected else { return nil }
            return state.model.selected == udid
        }
    }

    func minX(of element: AXHandle) async throws -> Double? {
        try call { state in
            guard case .pose(_, let index) = try Self.node(element, in: state) else { return nil }
            return state.model.buttonXs[index % state.model.buttonXs.count] + Double(index / state.model.buttonXs.count) * 200
        }
    }

    func select(_ row: AXHandle) async throws {
        try call { state in
            guard case .row(let udid) = try Self.node(row, in: state) else { throw AXFailure.other(-25_200) }
            if !state.model.selectFailures.isEmpty { throw state.model.selectFailures.removeFirst() }
            state.model.selects.append(udid)
            if !state.model.ignoresSelect { state.model.selected = udid }
            if state.model.hangAfterSelect > 0 {
                state.model.hungUntil = clock.now.addingTimeInterval(state.model.hangAfterSelect)
                state.model.hangAfterSelect = 0
            }
            if state.model.loadingAfterSelect > 0 {
                state.model.loadingUntil = clock.now.addingTimeInterval(state.model.loadingAfterSelect)
            }
            if state.model.selectUnacknowledged {
                state.model.selectUnacknowledged = false
                throw AXFailure.cannotComplete
            }
        }
    }

    func press(_ button: AXHandle) async throws {
        try call { state in
            if case .menuItem(let title) = try Self.node(button, in: state) {
                state.model.menuPresses.append(title)
                if title == "New Window", state.model.newWindowOpens { state.model.mainWindowOpen = true }
                if !state.model.newWindowFailures.isEmpty { throw state.model.newWindowFailures.removeFirst() }
                return
            }
            guard case .pose(let udid, let index) = try Self.node(button, in: state) else { throw AXFailure.other(-25_200) }
            if !state.model.pressFailures.isEmpty {
                throw state.model.pressFailures.removeFirst()
            }
            state.model.presses.append((udid, index))
            if let next = state.model.selectionAfterPress { state.model.selected = next }
        }
    }

    func reset() async {
        state.withLock {
            $0.nodes.removeAll()
            $0.model.resets += 1
        }
    }

    // MARK: - Helpers

    private func call<T>(_ body: (inout (model: Model, nodes: [Int: Node], next: Int)) throws -> T) throws -> T {
        try state.withLock { state in
            state.model.calls += 1
            if !state.model.failures.isEmpty { throw state.model.failures.removeFirst() }
            if let until = state.model.hungUntil, clock.now < until { throw AXFailure.cannotComplete }
            if let at = state.model.mainWindowOpensAt, clock.now >= at { state.model.mainWindowOpen = true }
            if let at = state.model.rowsAppearAt, clock.now >= at { state.model.hiddenRows = [] }
            if let until = state.model.loadingUntil, clock.now >= until { state.model.loadingUntil = nil }
            return try body(&state)
        }
    }

    private static func handle(for node: Node, in state: inout (model: Model, nodes: [Int: Node], next: Int)) -> AXHandle {
        state.next += 1
        state.nodes[state.next] = node
        return AXHandle(id: state.next)
    }

    private static func node(_ handle: AXHandle, in state: (model: Model, nodes: [Int: Node], next: Int)) throws -> Node {
        guard let node = state.nodes[handle.id] else { throw AXFailure.invalidElement }
        return node
    }

    private static func rowNodes(_ model: Model) -> [Node] {
        model.devices.filter { !model.hiddenRows.contains($0.udid) }.map { .row($0.udid) }
    }

    private static func role(_ node: Node) -> String {
        switch node {
        case .menuBar: "AXMenuBar"
        case .menuBarItem: "AXMenuBarItem"
        case .menu: "AXMenu"
        case .menuItem: "AXMenuItem"
        case .mainWindow, .compactWindow: "AXWindow"
        case .group, .actionBar: "AXGroup"
        case .outline: "AXOutline"
        case .row: "AXRow"
        case .cell: "AXCell"
        case .toolbar: "AXToolbar"
        case .decoy, .home, .pose: "AXButton"
        }
    }

    private static func identifier(_ node: Node) -> String? {
        switch node {
        case .mainWindow: mainIdentifier
        case .compactWindow(let udid): "com.apple.dt.DeviceKit.DeviceWindow-\(udid)"
        case .cell(let udid): "TableRow.Device.\(udid)"
        case .decoy, .pose: poseIdentifier
        case .home: "com.apple.devicekit.actionbar.control.home"
        default: nil
        }
    }

    private static func title(of node: Node, model: Model) -> String? {
        switch node {
        case .menuItem(let title):
            return title
        case .menuBarItem:
            return "File"
        case .mainWindow:
            if model.loadingUntil != nil { return "Loading…" }
            if let override = model.titleOverride { return override }
            return model.devices.first { $0.udid == model.selected }.map { title($0.name) } ?? "Device Hub"
        case .compactWindow(let udid):
            return model.devices.first { $0.udid == udid }.map { title($0.name) }
        case .pose:
            return ""
        default:
            return nil
        }
    }
}

/// Hands out one fake tree.
struct FakeAccessibilityConnector: AccessibilityConnecting {
    let tree: FakeDeviceHubTree

    func tree(forProcess pid: Int32) async -> any AccessibilityTree {
        tree
    }
}

/// Host facts and a launcher, scripted.
final class FakeDeviceHubHost: DeviceHubHost {
    struct Facts: Sendable {
        var isSupported = true
        var desktopSession = true
        var trusted = true
        var hostName: String? = "ExampleTerminal"
        var running: [DeviceHubApp] = [
            DeviceHubApp(path: "/Applications/Xcode.app/Contents/Applications/DeviceHub.app", processIdentifier: 42, version: "27.3")
        ]
        var installed: [String] = ["/Applications/Xcode.app/Contents/Applications/DeviceHub.app"]
        var developerDirectory: String? = "/Applications/Xcode.app/Contents/Developer"
        /// Whether a launch makes the copy appear as running.
        var launchStarts = true
        var launches: [String] = []
        /// Bundle identifiers by path; a path missing here does not exist.
        var bundles: [String: String] = [
            "/Applications/Xcode.app/Contents/Applications/DeviceHub.app": "com.apple.dt.Devices"
        ]
    }

    private let state: Mutex<Facts>

    init(_ facts: Facts = Facts()) {
        state = Mutex(facts)
    }

    var facts: Facts { state.withLock { $0 } }

    var isSupported: Bool { state.withLock { $0.isSupported } }
    func hasDesktopSession() -> Bool { state.withLock { $0.desktopSession } }
    func isAccessibilityTrusted() -> Bool { state.withLock { $0.trusted } }
    func accessibilityHostName() -> String? { state.withLock { $0.hostName } }
    func runningCopies() -> [DeviceHubApp] { state.withLock { $0.running } }
    func installedCopies() -> [String] { state.withLock { $0.installed } }
    func selectedDeveloperDirectory() async -> String? { state.withLock { $0.developerDirectory } }
    func version(ofAppAt path: String) -> String? { "27.3" }
    func fileExists(atPath path: String) -> Bool { state.withLock { $0.bundles[path] != nil } }
    func bundleIdentifier(ofAppAt path: String) -> String? {
        state.withLock { $0.bundles[path].flatMap { $0.isEmpty ? nil : $0 } }
    }

    func launch(appAt path: String) async throws {
        state.withLock { facts in
            facts.launches.append(path)
            if facts.launchStarts {
                facts.running = [DeviceHubApp(path: path, processIdentifier: 77, version: "27.3")]
            }
        }
    }
}
