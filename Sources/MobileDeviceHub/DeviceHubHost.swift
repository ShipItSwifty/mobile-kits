import Foundation

/// The host facts and the one process action a Device Hub session needs.
protocol DeviceHubHost: Sendable {
    /// Whether this is a Mac.
    var isSupported: Bool { get }
    /// Whether this process runs in the Mac's desktop session.
    func hasDesktopSession() -> Bool
    /// Whether macOS Accessibility is granted to the app responsible for this process. Never prompts.
    func isAccessibilityTrusted() -> Bool
    /// The name of the app that macOS holds responsible for this process, as a best guess.
    func accessibilityHostName() -> String?
    /// Every running Device Hub.
    func runningCopies() -> [DeviceHubApp]
    /// The paths of every installed Device Hub.
    func installedCopies() -> [String]
    /// `xcode-select -p`, or `nil` when it cannot be read.
    func selectedDeveloperDirectory() async -> String?
    /// The bundle version of the app at `path`.
    func version(ofAppAt path: String) -> String?
    /// Starts the app at `path` in the background, without bringing it to the front.
    func launch(appAt path: String) async throws
}

extension DeviceHubAvailability {
    /// Decides availability from host facts, in order: host, desktop session, Accessibility, then
    /// which copy runs or would be started.
    ///
    /// One running copy is used. Several running copies, or none running and several installed
    /// with none inside the Xcode `developerDirectory` belongs to, are reported rather than guessed
    /// between. With none running, the copy inside the selected Xcode is preferred.
    static func resolve(host: any DeviceHubHost, developerDirectory: String?) -> DeviceHubAvailability {
        guard host.isSupported else { return .unsupportedHost }
        guard host.hasDesktopSession() else { return .noDesktopSession }
        guard host.isAccessibilityTrusted() else { return .accessibilityNotGranted(hostApp: host.accessibilityHostName()) }
        let running = host.runningCopies()
        if running.count == 1, let app = running.first { return .running(app) }
        if running.count > 1 { return .multipleCopies(running.map(\.path).sorted()) }
        let installed = Array(Set(host.installedCopies().map(standardized))).sorted()
        if let developerDirectory {
            let xcode = standardized((developerDirectory as NSString).deletingLastPathComponent) + "/"
            if let preferred = installed.first(where: { $0.hasPrefix(xcode) }) {
                return .launchable(DeviceHubApp(path: preferred, version: host.version(ofAppAt: preferred)))
            }
        }
        if installed.count == 1, let only = installed.first {
            return .launchable(DeviceHubApp(path: only, version: host.version(ofAppAt: only)))
        }
        return installed.isEmpty ? .notInstalled : .multipleCopies(installed)
    }

    private static func standardized(_ path: String) -> String {
        let trimmed = (path as NSString).standardizingPath
        return trimmed.hasSuffix("/") && trimmed.count > 1 ? String(trimmed.dropLast()) : trimmed
    }
}
