import Foundation

/// A sidebar row of the main window.
struct DeviceHubRow: Sendable, Equatable {
    let handle: AXHandle
    /// From the `TableRow.Device.<UDID>` identifier on the row's children.
    let udid: String
    let selected: Bool
}

/// A pose button in tree order.
struct DeviceHubPoseButton: Sendable, Equatable {
    let handle: AXHandle
    let description: String?
    let minX: Double?
}

/// Whether a window's pose buttons can be pressed by position.
enum DeviceHubPoseLayout: Sendable, Equatable {
    /// Exactly three, left to right, and, when labelled in English, Closed, Partially Open, Open.
    case valid
    /// Not exactly three.
    case wrongCount(Int)
    /// Three, but not strictly left to right, or English labels in another order.
    case outOfOrder
}

/// One read of a Device Hub window.
struct DeviceHubWindow: Sendable, Equatable {
    let handle: AXHandle
    let kind: DeviceHubWindowKind
    let title: String?
    /// The main window's sidebar rows; empty for a compact window.
    let rows: [DeviceHubRow]
    let buttons: [DeviceHubPoseButton]

    /// The UDID of the selected sidebar row, when exactly one is selected.
    var selectedUDID: String? {
        let selected = rows.filter(\.selected)
        return selected.count == 1 ? selected.first?.udid : nil
    }

    func row(_ udid: String) -> DeviceHubRow? {
        rows.first { $0.udid == udid }
    }
}

/// Reads Device Hub's windows, sidebar rows, and pose buttons from its Accessibility tree.
///
/// The layout is private to Device Hub: the main window's identifier contains
/// `DeviceManagementWindow`, its sidebar is an `AXOutline` whose rows carry `TableRow.Device.<UDID>`
/// on their children, and a foldable's action bar holds three `AXButton`s whose identifier starts
/// with ``posePrefix`` and ends with ``poseSuffix``, with an empty title and the pose in the
/// description. The middle of the identifier names the device model, so it is not pinned.
struct DeviceHubWindowReader: Sendable {
    static let mainWindowMarker = "DeviceManagementWindow"
    /// The File menu item that opens a main window. Matched in English only: with another language the
    /// item is not found and nothing is pressed.
    static let newWindowTitle = "New Window"
    static let rowPrefix = "TableRow.Device."
    static let posePrefix = "com.apple.dt.coredevicepop.actionbar.control."
    static let poseSuffix = ".poses"
    /// The separator between a device name and the OS version in a window title (an en dash).
    static let titleSeparator = " \u{2013} "

    /// Nodes walked looking for the sidebar, per row looking for its device, and for pose buttons.
    static let outlineSearchLimit = 60
    static let rowSearchLimit = 12
    static let buttonSearchLimit = 4000

    let ax: AccessibilityCaller

    /// Whether `title` names the device `name`: exactly, or followed by the separator and more.
    static func titleMatches(_ title: String?, name: String) -> Bool {
        guard let title else { return false }
        return title == name || title.hasPrefix(name + titleSeparator)
    }

    /// Checks the buttons can be pressed by position.
    static func layout(of buttons: [DeviceHubPoseButton]) -> DeviceHubPoseLayout {
        guard buttons.count == DeviceHubPose.allCases.count else { return .wrongCount(buttons.count) }
        let xs = buttons.map(\.minX)
        for index in 1..<xs.count {
            guard let previous = xs[index - 1], let current = xs[index], previous < current else { return .outOfOrder }
        }
        let english = Set(DeviceHubPose.allCases.map(\.englishDescription))
        let descriptions = buttons.map(\.description)
        if descriptions.allSatisfy({ $0.map(english.contains) ?? false }) {
            let expected = DeviceHubPose.allCases.sorted { $0.rawValue < $1.rawValue }.map(\.englishDescription)
            guard descriptions.compactMap({ $0 }) == expected else { return .outOfOrder }
        }
        return .valid
    }

    /// The main window, or a compact window showing `target`, whichever exists; a compact window
    /// is preferred because using it changes nothing the person sees.
    func locate(_ target: DeviceHubTarget, phase: DeviceHubPhase) async throws -> DeviceHubWindow? {
        var main: DeviceHubWindow?
        for window in try await ax.list(phase, { try await $0.windows() }) {
            let identifier = try await ax.read(phase) { try await $0.string(.identifier, of: window) } ?? ""
            let title = try await ax.read(phase) { try await $0.string(.title, of: window) }
            let outline = try await findOutline(in: window, phase: phase)
            if identifier.contains(Self.mainWindowMarker), let outline {
                if main == nil {
                    main = DeviceHubWindow(
                        handle: window, kind: .main, title: title, rows: try await rows(of: outline, phase: phase),
                        buttons: try await poseButtons(in: window, phase: phase))
                }
                continue
            }
            guard !identifier.contains(Self.mainWindowMarker), outline == nil, Self.titleMatches(title, name: target.name) else {
                continue
            }
            let buttons = try await poseButtons(in: window, phase: phase)
            if Self.layout(of: buttons) == .valid {
                return DeviceHubWindow(handle: window, kind: .compact, title: title, rows: [], buttons: buttons)
            }
        }
        return main
    }

    /// The main window with its sidebar, or `nil` when it is not open or its sidebar is hidden.
    func mainWindow(phase: DeviceHubPhase) async throws -> DeviceHubWindow? {
        for window in try await ax.list(phase, { try await $0.windows() }) {
            let identifier = try await ax.read(phase) { try await $0.string(.identifier, of: window) } ?? ""
            guard identifier.contains(Self.mainWindowMarker), let outline = try await findOutline(in: window, phase: phase) else {
                continue
            }
            let title = try await ax.read(phase) { try await $0.string(.title, of: window) }
            return DeviceHubWindow(handle: window, kind: .main, title: title, rows: try await rows(of: outline, phase: phase), buttons: [])
        }
        return nil
    }

    /// Whether a main window is open, with or without its sidebar.
    func hasMainWindow(phase: DeviceHubPhase) async throws -> Bool {
        for window in try await ax.list(phase, { try await $0.windows() }) {
            let identifier = try await ax.read(phase) { try await $0.string(.identifier, of: window) } ?? ""
            if identifier.contains(Self.mainWindowMarker) { return true }
        }
        return false
    }

    /// The menu item that opens a main window.
    func newWindowItem(phase: DeviceHubPhase) async throws -> AXHandle? {
        guard let bar = try await ax.read(phase, { try await $0.menuBar() }) else { return nil }
        for barItem in try await ax.list(phase, { try await $0.children(of: bar) }) {
            for menu in try await ax.list(phase, { try await $0.children(of: barItem) }) {
                for item in try await ax.list(phase, { try await $0.children(of: menu) }) {
                    let title = try await ax.read(phase) { try await $0.string(.title, of: item) }
                    if title == Self.newWindowTitle { return item }
                }
            }
        }
        return nil
    }

    /// Reads `window` again: its title, rows when it is the main window, and its pose buttons.
    func reread(_ window: DeviceHubWindow, phase: DeviceHubPhase) async throws -> DeviceHubWindow {
        let title = try await ax.read(phase) { try await $0.string(.title, of: window.handle) }
        var rows: [DeviceHubRow] = []
        if window.kind == .main {
            guard let outline = try await findOutline(in: window.handle, phase: phase) else { throw StaleElement() }
            rows = try await self.rows(of: outline, phase: phase)
        }
        let buttons = try await poseButtons(in: window.handle, phase: phase)
        return DeviceHubWindow(handle: window.handle, kind: window.kind, title: title, rows: rows, buttons: buttons)
    }

    /// The sidebar outline, by a short breadth-first walk that skips the toolbar.
    func findOutline(in window: AXHandle, phase: DeviceHubPhase) async throws -> AXHandle? {
        var queue = [window]
        var seen = 0
        while !queue.isEmpty, seen < Self.outlineSearchLimit {
            let element = queue.removeFirst()
            seen += 1
            let role = try await ax.read(phase) { try await $0.string(.role, of: element) }
            if role == "AXOutline" { return element }
            if role == "AXToolbar" { continue }
            queue += try await ax.list(phase) { try await $0.children(of: element) }
        }
        return nil
    }

    /// The outline's rows that name a device.
    func rows(of outline: AXHandle, phase: DeviceHubPhase) async throws -> [DeviceHubRow] {
        var rows: [DeviceHubRow] = []
        for row in try await ax.list(phase, { try await $0.rows(of: outline) }) {
            guard let udid = try await deviceUDID(in: row, phase: phase) else { continue }
            let selected = try await ax.read(phase) { try await $0.bool(.selected, of: row) } ?? false
            rows.append(DeviceHubRow(handle: row, udid: udid, selected: selected))
        }
        return rows
    }

    /// The pose buttons in tree order, by a breadth-first walk that does not enter the sidebar,
    /// the toolbar, the menu bar, or a button.
    func poseButtons(in window: AXHandle, phase: DeviceHubPhase) async throws -> [DeviceHubPoseButton] {
        var found: [DeviceHubPoseButton] = []
        var queue = [window]
        var seen = 0
        while !queue.isEmpty, seen < Self.buttonSearchLimit {
            let element = queue.removeFirst()
            seen += 1
            let role = try await ax.read(phase) { try await $0.string(.role, of: element) } ?? ""
            if role == "AXButton" {
                let identifier = try await ax.read(phase) { try await $0.string(.identifier, of: element) } ?? ""
                if identifier.hasPrefix(Self.posePrefix), identifier.hasSuffix(Self.poseSuffix) {
                    let description = try await ax.read(phase) { try await $0.string(.description, of: element) }
                    let minX = try await ax.read(phase) { try await $0.minX(of: element) }
                    found.append(DeviceHubPoseButton(handle: element, description: description, minX: minX))
                }
                continue
            }
            if role == "AXOutline" || role == "AXToolbar" || role == "AXMenuBar" { continue }
            queue += try await ax.list(phase) { try await $0.children(of: element) }
        }
        return found
    }

    private func deviceUDID(in row: AXHandle, phase: DeviceHubPhase) async throws -> String? {
        var queue = [row]
        var seen = 0
        while !queue.isEmpty, seen < Self.rowSearchLimit {
            let element = queue.removeFirst()
            seen += 1
            let identifier = try await ax.read(phase) { try await $0.string(.identifier, of: element) } ?? ""
            if identifier.hasPrefix(Self.rowPrefix) {
                let udid = String(identifier.dropFirst(Self.rowPrefix.count))
                if !udid.isEmpty { return udid }
            }
            queue += try await ax.list(phase) { try await $0.children(of: element) }
        }
        return nil
    }
}
