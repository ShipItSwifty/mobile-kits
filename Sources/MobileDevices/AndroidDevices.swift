import AdbKit
import Foundation
import Logging
import MobileCore
import SwiftyShell

/// One device `adb devices -l` reports: an emulator or real hardware.
public struct AndroidDevice: Codable, Sendable, Hashable, Identifiable {
    /// adb connection states. Only `.device` accepts commands.
    public enum State: String, Codable, Sendable {
        case device
        case offline
        case unauthorized
        case bootloader
        case recovery
        case noPermissions = "no permissions"
        case unknown
    }

    public var serial: String
    public var state: State
    public var model: String?
    public var product: String?
    public var deviceName: String?
    public var transportID: String?

    public var id: String { serial }

    /// adb names emulators `emulator-<console port>`; everything else is hardware (USB or `host:port`).
    public var kind: DeviceKind { serial.hasPrefix("emulator-") ? .emulator : .physical }

    /// The emulator console port, from `emulator-<port>`.
    public var emulatorConsolePort: Int? {
        kind == .emulator ? Int(serial.dropFirst("emulator-".count)) : nil
    }

    public init(
        serial: String,
        state: State,
        model: String? = nil,
        product: String? = nil,
        deviceName: String? = nil,
        transportID: String? = nil
    ) {
        self.serial = serial
        self.state = state
        self.model = model
        self.product = product
        self.deviceName = deviceName
        self.transportID = transportID
    }
}

/// Inventory, boot waits, app management, and recovery for Android devices through `adb`.
public struct AndroidDeviceManager: Sendable {
    let shell: ShellContext
    let recordings: AndroidRecordingRegistry
    private let poll: (@Sendable (Duration) -> Poller)?
    let logger = Logger.forType(AndroidDeviceManager.self)

    /// Creates an Android device manager using `shell` for adb commands.
    ///
    /// - Parameters:
    ///   - recordings: Tracks running screen recordings. Defaults to the process-wide registry, so a
    ///     recording started by one manager value can be stopped by another; tests inject their own.
    ///   - poll: Builds the poller boot waits use; `nil` polls every 2 seconds. Injected in tests.
    public init(
        shell: ShellContext = .init(),
        recordings: AndroidRecordingRegistry = .shared,
        poll: (@Sendable (Duration) -> Poller)? = nil
    ) {
        self.shell = shell
        self.recordings = recordings
        self.poll = poll
    }

    func adb(_ serial: String? = nil) -> Adb {
        Adb(context: shell).device(serial)
    }

    // MARK: - Inventory

    /// Devices adb currently sees, in every state.
    public func list() async throws -> [AndroidDevice] {
        Self.parseDevices(try await devicesOutput())
    }

    /// The raw stdout of `adb devices -l`.
    public func devicesOutput() async throws -> String {
        try await ToolRunner.run(adb().devices(long: true), timeout: .seconds(30)).stdout
    }

    /// Returns `serial` when given; otherwise the only device in state `.device`, the way `adb`
    /// without `-s` picks its target.
    ///
    /// - Throws: `MobileKitError.commandFailed` with adb's own messages
    ///   (`no devices/emulators found`, `more than one device/emulator`) when there is not exactly one.
    public func resolveSerial(_ serial: String?) async throws -> String {
        if let serial { return serial }
        let ready = try await list().filter { $0.state == .device }
        guard let only = ready.first, ready.count == 1 else {
            let message = ready.isEmpty ? "adb: no devices/emulators found" : "adb: more than one device/emulator"
            logger.error("Cannot pick an Android device", metadata: ["ready": "\(ready.count)"])
            throw MobileKitError.commandFailed(command: ["adb"], exitCode: 1, output: message)
        }
        return only.serial
    }

    /// Parses `adb devices -l`.
    public static func parseDevices(_ output: String) -> [AndroidDevice] {
        output.split(whereSeparator: \.isNewline).compactMap { line -> AndroidDevice? in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, !text.hasPrefix("List of devices"), !text.hasPrefix("*") else { return nil }
            let fields = text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2 else { return nil }
            // "no permissions" is two words; it is followed by a bracketed hint.
            var index = 1
            let state: AndroidDevice.State
            if fields[1] == "no", fields.count > 2, fields[2] == "permissions" {
                state = .noPermissions
                index = 3
            } else {
                state = AndroidDevice.State(rawValue: fields[1]) ?? .unknown
                index = 2
            }
            var properties: [String: String] = [:]
            for field in fields.dropFirst(index) {
                let pair = field.split(separator: ":", maxSplits: 1).map(String.init)
                if pair.count == 2 { properties[pair[0]] = pair[1] }
            }
            return AndroidDevice(
                serial: fields[0], state: state, model: properties["model"], product: properties["product"],
                deviceName: properties["device"], transportID: properties["transport_id"]
            )
        }
    }

    // MARK: - Readiness

    /// Waits until `serial` is online and `sys.boot_completed` is `1`.
    ///
    /// - Parameter stop: Return an error to abort early, e.g. when the emulator process exited.
    public func waitForBoot(
        _ serial: String,
        timeout: Duration = .seconds(300),
        stop: (@Sendable () async -> Error?)? = nil
    ) async throws {
        logger.info("Waiting for Android boot", metadata: ["serial": "\(serial)"])
        let adb = adb(serial)
        let poller = poll?(timeout) ?? Poller(timeout: timeout, interval: .seconds(2))
        _ = try await poller.until("boot of \(serial)", stop: stop) { () -> Bool? in
            guard let output = try? await ToolRunner.capture(adb.getprop("sys.boot_completed"), timeout: .seconds(10)),
                output.exitCode == 0, output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            else { return nil }
            return true
        }
        logger.info("Android device booted", metadata: ["serial": "\(serial)"])
    }

    /// Whether the device answers a trivial shell command within `timeout`.
    public func isResponsive(_ serial: String, timeout: Duration = .seconds(10)) async -> Bool {
        guard let output = try? await ToolRunner.capture(adb(serial).shell(.arguments(["echo", "ok"])), timeout: timeout) else {
            return false
        }
        return output.exitCode == 0 && output.stdout.contains("ok")
    }

    // MARK: - Apps

    /// Installs an APK on a device. This mutates the device.
    ///
    /// - Parameters:
    ///   - grantPermissions: `-g`, grant every runtime permission at install.
    ///   - allowTestPackages: `-t`, needed for instrumentation APKs.
    public func install(
        apkAt path: String,
        on serial: String,
        replace: Bool = true,
        allowTestPackages: Bool = false,
        grantPermissions: Bool = false
    ) async throws {
        logger.info("Installing APK", metadata: ["serial": "\(serial)"])
        try await ToolRunner.run(
            adb(serial).install(
                path: path, replace: replace, allowTestPackages: allowTestPackages, grantAllPermissions: grantPermissions),
            timeout: .seconds(300)
        )
    }

    /// Uninstalls an installed package from a device. This mutates the device.
    public func uninstall(package: String, from serial: String) async throws {
        try await ToolRunner.run(adb(serial).uninstall(package: package), timeout: .seconds(60))
    }

    /// The launcher activity component (`package/.MainActivity`) for `package`.
    ///
    /// Queries the MAIN/LAUNCHER intent filter and takes the last output line that starts with
    /// `<package>/` and has no space; the class may live outside the package (flavors,
    /// `applicationIdSuffix`).
    public func launchableActivity(package: String, on serial: String) async throws -> String {
        let output = try await ToolRunner.run(
            adb(serial).cmd("package", arguments: Self.launcherQuery(package: package)), timeout: .seconds(30))
        guard let component = Self.parseLauncherComponent(output.stdout, package: package) else {
            logger.error("No launchable activity", metadata: ["serial": "\(serial)", "package": "\(package)"])
            throw MobileKitError.notFound("No launchable activity for \(package) on \(serial)")
        }
        return component
    }

    /// `adb shell cmd package resolve-activity --brief` arguments selecting the LAUNCHER activity.
    /// Without the MAIN/LAUNCHER filter the query matches nothing useful, or the system resolver.
    public static func resolveLauncherArguments(package: String) -> [String] {
        Adb().cmd("package", arguments: launcherQuery(package: package)).command().arguments
    }

    /// `resolve-activity --brief` with the MAIN/LAUNCHER intent limited to `package` (`-p`).
    static func launcherQuery(package: String) -> [String] {
        ["resolve-activity", "--brief"] + AdbIntent.launcher(package: package).arguments
    }

    /// The `<package>/<class>` component in `resolve-activity --brief` output, or `nil` when
    /// nothing launchable matched. Only the package half is checked, since the class can live elsewhere.
    public static func parseLauncherComponent(_ output: String, package: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { $0.hasPrefix(package + "/") && !$0.contains(" ") }
    }

    /// Starts the app's launcher activity (or `activity` when given).
    public func launch(
        package: String,
        on serial: String,
        activity: String? = nil,
        extras: [String: String] = [:]
    ) async throws {
        let component: String
        if let activity {
            component = activity.contains("/") ? activity : "\(package)/\(activity)"
        } else {
            component = try await launchableActivity(package: package, on: serial)
        }
        logger.info("Launching app", metadata: ["serial": "\(serial)", "package": "\(package)"])
        let intent = AdbIntent(
            component: component, extras: extras.sorted { $0.key < $1.key }.map { AdbIntentExtra.string($0.key, $0.value) })
        try await startActivity(intent, on: serial, timeout: .seconds(60))
        logger.info("Launched app", metadata: ["serial": "\(serial)", "package": "\(package)"])
    }

    /// Runs `am start`, treating a reported error as a failure whatever the exit status.
    ///
    /// Recent Android versions exit 1 when nothing was started; older ones print the error and exit 0.
    func startActivity(_ intent: AdbIntent, on serial: String, timeout: Duration) async throws {
        let command = adb(serial).amStartActivity(intent)
        let output = try await ToolRunner.run(command, timeout: timeout)
        let reported = (output.stdout + "\n" + output.stderr).split(whereSeparator: \.isNewline)
            .contains { $0.hasPrefix("Error:") || $0.hasPrefix("Error type ") }
        guard reported else { return }
        logger.error("am start reported an error", metadata: ["serial": "\(serial)"])
        throw ToolRunner.commandFailed(argv: ["adb"] + command.command().arguments, output: output)
    }

    /// Starts the app with ``AndroidLaunchOptions``: optional force-stop, `--activity-clear-top`,
    /// environment extras, and launch arguments. See ``amStartArguments(component:arguments:environment:clearTop:)``.
    public func launch(package: String, on serial: String, options: AndroidLaunchOptions) async throws {
        let component: String
        if let activity = options.activity {
            component = activity.contains("/") ? activity : "\(package)/\(activity)"
        } else {
            component = try await launchableActivity(package: package, on: serial)
        }
        let forceStop = options.forceStopFirst ?? !options.environment.isEmpty
        logger.info("Launching app", metadata: ["serial": "\(serial)", "package": "\(package)", "forceStop": "\(forceStop)"])
        if forceStop {
            try await terminate(package: package, on: serial)
        }
        let intent = Self.launchIntent(
            component: component, arguments: options.arguments, environment: options.environment, clearTop: options.clearTop)
        try await startActivity(intent, on: serial, timeout: .seconds(60))
        logger.info("Launched app", metadata: ["serial": "\(serial)", "package": "\(package)"])
    }

    /// `shell am start [--activity-clear-top] -n <component>` with `environment` as `--es KEY VALUE`
    /// extras, sorted by key, since Android apps have no process environment.
    ///
    /// One launch argument goes as `--es arg <value>`. Several go as one `--es args <json>` string
    /// extra holding a JSON array of strings, such as `["-flag","a,b"]`, which the app decodes with
    /// `org.json.JSONArray(intent.getStringExtra("args"))`. A JSON string carries every value as is:
    /// `am`'s own string-array extras (`--esa`) split at commas, keep the backslash of an escaped
    /// comma, and drop trailing empty elements, and repeated `--es arg` extras overwrite each other.
    /// Every key and value is quoted for the device shell, because `adb shell` joins its arguments
    /// and the device shell splits them again.
    public static func amStartArguments(
        component: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        clearTop: Bool = true
    ) -> [String] {
        let intent = launchIntent(component: component, arguments: arguments, environment: environment, clearTop: clearTop)
        return Adb().amStartActivity(intent).command().arguments
    }

    /// The intent ``amStartArguments(component:arguments:environment:clearTop:)`` starts.
    static func launchIntent(
        component: String,
        arguments: [String],
        environment: [String: String],
        clearTop: Bool
    ) -> AdbIntent {
        var extras = environment.sorted { $0.key < $1.key }.map { AdbIntentExtra.string($0.key, $0.value) }
        switch arguments.count {
        case 0: break
        case 1: extras.append(.string("arg", arguments[0]))
        default: extras.append(.string("args", jsonArray(arguments)))
        }
        return AdbIntent(component: component, flags: clearTop ? [.clearTop] : [], extras: extras)
    }

    /// `values` as a compact JSON array of strings, escaping only what JSON requires.
    static func jsonArray(_ values: [String]) -> String {
        "[" + values.map(jsonString).joined(separator: ",") + "]"
    }

    private static func jsonString(_ value: String) -> String {
        var escaped = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": escaped += "\\\""
            case "\\": escaped += "\\\\"
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                escaped += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped + "\""
    }

    /// `am force-stop`.
    public func terminate(package: String, on serial: String) async throws {
        try await ToolRunner.run(adb(serial).amForceStop(package: package), timeout: .seconds(30))
    }

    /// Force-stops and launches the app again, keeping its data.
    public func relaunch(package: String, on serial: String, activity: String? = nil) async throws {
        try await terminate(package: package, on: serial)
        try await launch(package: package, on: serial, activity: activity)
    }

    /// **Mutating**: `pm clear`, deleting the app's data.
    public func clearData(package: String, on serial: String) async throws {
        logger.info("Clearing app data", metadata: ["serial": "\(serial)", "package": "\(package)"])
        try await ToolRunner.run(adb(serial).pmClear(package: package), timeout: .seconds(60))
        logger.info("Cleared app data", metadata: ["serial": "\(serial)", "package": "\(package)"])
    }

    // MARK: - Recovery

    /// Restarts the local adb server, which recovers devices stuck `offline` after a host sleep.
    public func restartServer() async throws {
        logger.warning("Restarting adb server")
        _ = try await ToolRunner.capture(adb().killServer(), timeout: .seconds(30))
        try await ToolRunner.run(adb().startServer(), timeout: .seconds(60))
    }

    /// Reconnects an offline or unresponsive device: `adb reconnect`, then a server restart if it
    /// is still not responding.
    public func recover(_ serial: String, timeout: Duration = .seconds(120)) async throws -> RecoveryReport {
        logger.warning("Recovering Android device", metadata: ["serial": "\(serial)"])
        var steps: [String] = []
        _ = try? await ToolRunner.capture(adb(serial).reconnect(), timeout: .seconds(30))
        steps.append("reconnect")
        if await isResponsive(serial) {
            return RecoveryReport(steps: steps + ["responsive"], recovered: true)
        }
        try await restartServer()
        steps.append("restart adb server")
        do {
            try await waitForBoot(serial, timeout: timeout)
            steps.append("booted")
        } catch {
            logger.error("Android device did not come back", metadata: ["serial": "\(serial)", "error": "\(error)"])
            return RecoveryReport(steps: steps + ["still unresponsive"], recovered: false)
        }
        let recovered = await isResponsive(serial)
        return RecoveryReport(steps: steps + [recovered ? "responsive" : "still unresponsive"], recovered: recovered)
    }
}
