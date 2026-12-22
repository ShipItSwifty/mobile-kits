import Foundation
import Logging
import MobileCore
import SwiftyShell
import XcodeBuildKit

#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
#endif

/// This Mac's facts and launcher. On another host every check fails closed.
struct SystemDeviceHubHost: DeviceHubHost {
    private let logger = Logger.forType(SystemDeviceHubHost.self)

    #if os(macOS)
    var isSupported: Bool { true }

    func hasDesktopSession() -> Bool {
        CGSessionCopyCurrentDictionary() != nil
    }

    func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Walks parent processes upward and names the first that is an `.app`: the app macOS most
    /// likely holds responsible for this process. A best guess; tmux, ssh, and background services
    /// break the chain.
    func accessibilityHostName() -> String? {
        var pid = getpid()
        var visited = Set<pid_t>()
        while pid > 1, visited.insert(pid).inserted {
            if let app = NSRunningApplication(processIdentifier: pid), app.bundleURL?.pathExtension == "app" {
                return app.localizedName
            }
            guard let parent = Self.parent(of: pid) else { return nil }
            pid = parent
        }
        return nil
    }

    func runningCopies() -> [DeviceHubApp] {
        NSRunningApplication.runningApplications(withBundleIdentifier: DeviceHubController.bundleIdentifier).compactMap { app in
            guard let path = app.bundleURL?.path else { return nil }
            return DeviceHubApp(path: path, processIdentifier: app.processIdentifier, version: version(ofAppAt: path))
        }
    }

    func installedCopies() -> [String] {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: DeviceHubController.bundleIdentifier).map(\.path)
    }

    func selectedDeveloperDirectory() async -> String? {
        do {
            let output = try await ToolRunner.run(XcodeSelect().printPath(), timeout: .seconds(15))
            let path = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return path.isEmpty ? nil : path
        } catch {
            logger.error("Could not read the selected Xcode", metadata: ["error": "\(error)"])
            return nil
        }
    }

    func version(ofAppAt path: String) -> String? {
        Bundle(path: path)?.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    func fileExists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    func bundleIdentifier(ofAppAt path: String) -> String? {
        Bundle(path: path)?.bundleIdentifier
    }

    func launch(appAt path: String) async throws {
        try await Self.open(URL(fileURLWithPath: path))
    }

    @MainActor
    private static func open(_ url: URL) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    private static func parent(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let parent = info.kp_eproc.e_ppid
        return parent > 0 ? parent : nil
    }
    #else
    var isSupported: Bool { false }
    func hasDesktopSession() -> Bool { false }
    func isAccessibilityTrusted() -> Bool { false }
    func accessibilityHostName() -> String? { nil }
    func runningCopies() -> [DeviceHubApp] { [] }
    func installedCopies() -> [String] { [] }
    func selectedDeveloperDirectory() async -> String? { nil }
    func version(ofAppAt path: String) -> String? { nil }
    func fileExists(atPath path: String) -> Bool { false }
    func bundleIdentifier(ofAppAt path: String) -> String? { nil }
    func launch(appAt path: String) async throws {
        throw MobileKitError.unsupportedHost("Device Hub needs macOS")
    }
    #endif
}

/// Opens the system Accessibility tree of a process.
struct SystemAccessibilityConnector: AccessibilityConnecting {
    /// How long one Accessibility call waits for Device Hub before it answers `cannotComplete`.
    static let messagingTimeout: Float = 2

    func tree(forProcess pid: Int32) async -> any AccessibilityTree {
        #if os(macOS)
        SystemAccessibilityTree(pid: pid, messagingTimeout: Self.messagingTimeout)
        #else
        UnsupportedAccessibilityTree()
        #endif
    }
}

#if os(macOS)
/// The Accessibility API for one application.
///
/// The C calls block for up to the messaging timeout each, so they run on this actor's own serial
/// queue instead of the cooperative pool. `AXUIElement` is not `Sendable`, so elements stay in a
/// table here and callers get ``AXHandle``s.
actor SystemAccessibilityTree: AccessibilityTree {
    private let queue: DispatchSerialQueue
    private let application: AXUIElement
    private var elements: [Int: AXUIElement] = [:]
    private var nextID = 0

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    init(pid: Int32, messagingTimeout: Float) {
        queue = DispatchSerialQueue(label: "MobileDeviceHub.Accessibility")
        application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, messagingTimeout)
    }

    func menuBar() throws -> AXHandle? {
        guard let value = try copy(application, kAXMenuBarAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return register(unsafeDowncast(value, to: AXUIElement.self))
    }

    func windows() throws -> [AXHandle] {
        try handles(copy(application, kAXWindowsAttribute))
    }

    func children(of element: AXHandle) throws -> [AXHandle] {
        try handles(copy(try resolve(element), kAXChildrenAttribute))
    }

    func rows(of outline: AXHandle) throws -> [AXHandle] {
        let element = try resolve(outline)
        if let rows = try copy(element, kAXRowsAttribute) {
            return handles(rows)
        }
        return try handles(copy(element, kAXChildrenAttribute))
    }

    func string(_ attribute: AXAttribute, of element: AXHandle) throws -> String? {
        try copy(try resolve(element), attribute.rawValue) as? String
    }

    func bool(_ attribute: AXAttribute, of element: AXHandle) throws -> Bool? {
        guard let value = try copy(try resolve(element), attribute.rawValue), CFGetTypeID(value) == CFBooleanGetTypeID() else {
            return nil
        }
        return CFBooleanGetValue(unsafeDowncast(value, to: CFBoolean.self))
    }

    func minX(of element: AXHandle) throws -> Double? {
        guard let value = try copy(try resolve(element), kAXPositionAttribute), CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        guard AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgPoint, &point) else { return nil }
        return Double(point.x)
    }

    func select(_ row: AXHandle) throws {
        let status = AXUIElementSetAttributeValue(try resolve(row), kAXSelectedAttribute as CFString, kCFBooleanTrue)
        guard status == .success else { throw Self.failure(status) }
    }

    func press(_ button: AXHandle) throws {
        let status = AXUIElementPerformAction(try resolve(button), kAXPressAction as CFString)
        guard status == .success else { throw Self.failure(status) }
    }

    func reset() {
        elements.removeAll()
    }

    private func resolve(_ handle: AXHandle) throws -> AXUIElement {
        guard let element = elements[handle.id] else { throw AXFailure.invalidElement }
        return element
    }

    private func copy(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
        try Task.checkCancellation()
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        switch status {
        case .success: return value
        case .noValue, .attributeUnsupported: return nil
        default: throw Self.failure(status)
        }
    }

    private func handles(_ value: CFTypeRef?) -> [AXHandle] {
        guard let value, CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
        let array = unsafeDowncast(value, to: CFArray.self)
        var result: [AXHandle] = []
        for index in 0..<CFArrayGetCount(array) {
            guard let raw = CFArrayGetValueAtIndex(array, index) else { continue }
            let object = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
            guard CFGetTypeID(object) == AXUIElementGetTypeID() else { continue }
            result.append(register(unsafeDowncast(object, to: AXUIElement.self)))
        }
        return result
    }

    private func register(_ element: AXUIElement) -> AXHandle {
        nextID += 1
        elements[nextID] = element
        return AXHandle(id: nextID)
    }

    private static func failure(_ status: AXError) -> AXFailure {
        switch status {
        case .cannotComplete: .cannotComplete
        case .invalidUIElement: .invalidElement
        case .apiDisabled: .apiDisabled
        default: .other(status.rawValue)
        }
    }
}
#else
/// The tree on a host without Accessibility: every call reports the API as unavailable.
struct UnsupportedAccessibilityTree: AccessibilityTree {
    func menuBar() async throws -> AXHandle? { throw AXFailure.apiDisabled }
    func windows() async throws -> [AXHandle] { throw AXFailure.apiDisabled }
    func children(of element: AXHandle) async throws -> [AXHandle] { throw AXFailure.apiDisabled }
    func rows(of outline: AXHandle) async throws -> [AXHandle] { throw AXFailure.apiDisabled }
    func string(_ attribute: AXAttribute, of element: AXHandle) async throws -> String? { throw AXFailure.apiDisabled }
    func bool(_ attribute: AXAttribute, of element: AXHandle) async throws -> Bool? { throw AXFailure.apiDisabled }
    func minX(of element: AXHandle) async throws -> Double? { throw AXFailure.apiDisabled }
    func select(_ row: AXHandle) async throws { throw AXFailure.apiDisabled }
    func press(_ button: AXHandle) async throws { throw AXFailure.apiDisabled }
    func reset() async {}
}
#endif
