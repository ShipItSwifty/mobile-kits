import AVDManagerKit
import AdbKit
import EmulatorKit
import Foundation
import Logging
import MobileCore
import SwiftyShell

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Options for booting an AVD.
public struct EmulatorBootOptions: Sendable, Equatable {
    /// `-no-window -no-audio -no-boot-anim`; required on hosts without a display.
    public var headless: Bool
    public var gpu: String?
    public var snapshot: EmulatorSnapshot
    public var wipeData: Bool
    /// Lets several emulators run from one AVD at once.
    public var readOnly: Bool
    /// Console port (even, 5554–5682). Picks the first free one when `nil`.
    public var port: Int?
    public var additionalArguments: [String]
    /// Keeps the emulator a child of the caller instead of starting it in its own session, so it
    /// ends with the caller's process. ``AndroidEmulatorManager/stop(_:grace:)`` then tears the
    /// child down gracefully. Output is not written to a log file.
    public var attached: Bool

    public init(
        headless: Bool = false,
        gpu: String? = nil,
        snapshot: EmulatorSnapshot = .loadOnly,
        wipeData: Bool = false,
        readOnly: Bool = false,
        port: Int? = nil,
        additionalArguments: [String] = [],
        attached: Bool = false
    ) {
        self.headless = headless
        self.gpu = gpu
        self.snapshot = snapshot
        self.wipeData = wipeData
        self.readOnly = readOnly
        self.port = port
        self.additionalArguments = additionalArguments
        self.attached = attached
    }
}

/// An emulator process started by ``AndroidEmulatorManager/start(avd:options:logPath:)``.
///
/// The caller owns it: `AndroidEmulatorManager.stop` stops only emulators this handle
/// describes, never one that was already running.
public struct EmulatorInstance: Sendable, Equatable {
    public var avd: String
    /// `emulator-<port>`.
    public var serial: String
    /// Process id (also its process group when the emulator runs in its own session).
    public var pid: Int32
    public var logPath: String?
    /// The child process of an ``EmulatorBootOptions/attached`` emulator; `nil` when detached.
    public var process: (any SpawnedProcess)?

    public init(avd: String, serial: String, pid: Int32, logPath: String? = nil, process: (any SpawnedProcess)? = nil) {
        self.avd = avd
        self.serial = serial
        self.pid = pid
        self.logPath = logPath
        self.process = process
    }

    public static func == (lhs: EmulatorInstance, rhs: EmulatorInstance) -> Bool {
        lhs.avd == rhs.avd && lhs.serial == rhs.serial && lhs.pid == rhs.pid && lhs.logPath == rhs.logPath
    }

    /// Whether the emulator process is alive or gone.
    public enum Liveness: Sendable, Equatable {
        case running
        /// `exitCode` is `nil` when the process is gone but was not our child, so there is no status to reap.
        case exited(exitCode: Int32?)
    }

    /// Non-blocking liveness check. A detached child that has exited stays a zombie until reaped, so
    /// `kill(pid, 0)` alone reports it alive; `waitpid(WNOHANG)` both detects and reaps it.
    public func liveness() -> Liveness {
        // An attached child is reaped by its own process handle; reaping it here would race that.
        if process != nil { return kill(pid, 0) == 0 || errno == EPERM ? .running : .exited(exitCode: nil) }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid {
            let exited = (status & 0x7F) == 0
            return .exited(exitCode: exited ? (status >> 8) & 0xFF : 128 + (status & 0x7F))
        }
        if result == -1, errno == ECHILD {
            return kill(pid, 0) == 0 ? .running : .exited(exitCode: nil)
        }
        return .running
    }

    /// Whether the emulator process is still alive. Reaps it when it has exited.
    public func isRunning() -> Bool {
        liveness() == .running
    }

    /// The last `lines` lines of the emulator log, for an error message.
    public func logTail(lines: Int = 25) -> String {
        guard let logPath, let text = try? String(contentsOfFile: logPath, encoding: .utf8) else { return "" }
        return text.split(separator: "\n", omittingEmptySubsequences: true).suffix(lines).joined(separator: "\n")
    }
}

/// Lists, creates, boots, stops, and recovers Android Virtual Devices.
public struct AndroidEmulatorManager: Sendable {
    private let shell: ShellContext
    private let devices: AndroidDeviceManager
    private let logger = Logger.forType(AndroidEmulatorManager.self)

    public init(shell: ShellContext = .init(), devices: AndroidDeviceManager? = nil) {
        self.shell = shell
        self.devices = devices ?? AndroidDeviceManager(shell: shell)
    }

    // MARK: - AVDs

    /// AVD names (`emulator -list-avds`).
    public func listAVDs() async throws -> [String] {
        let output = try await ToolRunner.run(Emulator(context: shell).listAVDs(), timeout: .seconds(30))
        return output.stdout.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            // The emulator prints INFO/WARNING lines on some hosts before the names.
            .filter { !$0.isEmpty && !$0.hasPrefix("INFO") && !$0.hasPrefix("WARNING") && !$0.contains(" ") }
    }

    /// **Mutating**: creates an AVD from an installed system image.
    public func createAVD(name: String, systemImage: String, deviceProfile: String? = nil, force: Bool = false) async throws {
        logger.info("Creating AVD", metadata: ["avd": "\(name)", "image": "\(systemImage)"])
        // avdmanager asks "Do you wish to create a custom hardware profile?"; answer no.
        let command = AVDManager(context: shell)
            .createAVD(name: name, package: systemImage, device: deviceProfile, force: force)
            .command()
            .stdin(.string("no\n"))
        try await ToolRunner.run(command.timeout(.seconds(120)), context: shell)
    }

    /// **Mutating**: deletes an AVD.
    public func deleteAVD(name: String) async throws {
        try await ToolRunner.run(AVDManager(context: shell).deleteAVD(name: name), timeout: .seconds(60))
    }

    // MARK: - Running emulators

    /// Serials of running emulators, whether or not this process started them.
    public func runningSerials() async throws -> [String] {
        try await devices.list().filter { $0.kind == .emulator }.map(\.serial)
    }

    /// The AVD a running emulator was started from (`adb emu avd name`).
    public func avdName(ofSerial serial: String) async throws -> String? {
        let output = try await ToolRunner.capture(
            Adb(context: shell).device(serial).emuAVDName(), timeout: .seconds(10))
        return output.stdout.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.isEmpty || $0 == "OK" ? nil : $0 }
    }

    /// The serial of a running emulator started from `avd`, if any.
    ///
    /// Each emulator is asked for its AVD name concurrently, so the worst case is one query
    /// timeout instead of one per emulator. With several matches the first in `adb devices` order wins.
    ///
    /// - Throws: The first query failure, only when no emulator matched.
    public func runningSerial(avd: String) async throws -> String? {
        try await runningSerial(avd: avd, among: try await devices.list())
    }

    func runningSerial(avd: String, among listing: [AndroidDevice]) async throws -> String? {
        let serials = listing.filter { $0.kind == .emulator }.map(\.serial)
        guard !serials.isEmpty else { return nil }
        let outcomes = await withTaskGroup(of: (Int, Result<String?, Error>).self) { group in
            for (index, serial) in serials.enumerated() {
                group.addTask {
                    do { return (index, .success(try await self.avdName(ofSerial: serial))) } catch { return (index, .failure(error)) }
                }
            }
            var collected: [Int: Result<String?, Error>] = [:]
            for await (index, outcome) in group { collected[index] = outcome }
            return collected
        }
        for index in serials.indices {
            if case .success(let name)? = outcomes[index], name == avd { return serials[index] }
        }
        for index in serials.indices {
            if case .failure(let error)? = outcomes[index] { throw error }
        }
        return nil
    }

    /// Starts `avd` in its own session (so it can outlive the caller; see ``EmulatorBootOptions/attached``
    /// to keep it a child instead) and returns once the process is launched. Call
    /// ``waitUntilBooted(_:timeout:)`` before using it. Stop it with `stop(_:)` when it is no longer needed.
    ///
    /// - Parameter logPath: Where emulator output goes; `$TMPDIR/emulator-<port>.log` by default.
    public func start(
        avd: String, options: EmulatorBootOptions = .init(), logPath: String? = nil
    ) async throws
        -> EmulatorInstance
    {
        try await start(avd: avd, options: options, logPath: logPath, listing: nil)
    }

    /// - Parameter listing: A device listing the caller just took, reused to pick the console port.
    func start(
        avd: String, options: EmulatorBootOptions, logPath: String?, listing: [AndroidDevice]?
    ) async throws -> EmulatorInstance {
        let port: Int
        if let requested = options.port {
            port = requested
        } else {
            port = try await freeConsolePort(listing: listing)
        }
        logger.info(
            "Starting emulator",
            metadata: ["avd": "\(avd)", "port": "\(port)", "headless": "\(options.headless)", "attached": "\(options.attached)"])
        var emulator = Emulator(context: shell)
            .start(
                avd: avd, noWindow: options.headless, noAudio: options.headless, noBootAnim: options.headless,
                gpu: options.gpu.map(EmulatorGPU.init), snapshot: options.snapshot, wipeData: options.wipeData,
                readOnly: options.readOnly, port: port
            )
            .trailingArguments(options.additionalArguments)
        let argv = [emulator.command().executableName] + emulator.command().arguments
        if options.attached {
            do {
                let process = try await emulator.spawn(teardown: .graceful)
                return EmulatorInstance(
                    avd: avd, serial: "emulator-\(port)", pid: process.processIdentifier, logPath: nil, process: process)
            } catch let error as ShellError {
                throw ToolRunner.map(error, argv: argv)
            }
        }
        let log = logPath ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("emulator-\(port).log")
        emulator = emulator.stdout(.file(path: log, append: true)).stderr(.file(path: log, append: true))
        let pid: Int32
        do {
            pid = try await emulator.spawnDetached()
        } catch let error as ShellError {
            throw ToolRunner.map(error, argv: argv)
        }
        return EmulatorInstance(avd: avd, serial: "emulator-\(port)", pid: pid, logPath: log)
    }

    /// Waits until the emulator has booted, failing fast if its process exits.
    public func waitUntilBooted(_ instance: EmulatorInstance, timeout: Duration = .seconds(300)) async throws {
        try await devices.waitForBoot(instance.serial, timeout: timeout) {
            instance.isRunning()
                ? nil
                : MobileKitError.processExited(
                    description: "Emulator \(instance.avd)", exitCode: nil, logTail: instance.logTail())
        }
    }

    /// Starts `avd` (or reuses an emulator already running it) and waits for boot.
    ///
    /// - Returns: The serial, and the instance when this call started it (`nil` when reused, so
    ///   the caller does not stop an emulator it does not own).
    public func boot(
        avd: String, options: EmulatorBootOptions = .init(), timeout: Duration = .seconds(300)
    ) async throws
        -> (serial: String, started: EmulatorInstance?)
    {
        let listing = try await devices.list()
        if let serial = try await runningSerial(avd: avd, among: listing) {
            logger.info("Reusing running emulator", metadata: ["avd": "\(avd)", "serial": "\(serial)"])
            try await devices.waitForBoot(serial, timeout: timeout)
            return (serial, nil)
        }
        let instance = try await start(avd: avd, options: options, logPath: nil, listing: listing)
        do {
            try await waitUntilBooted(instance, timeout: timeout)
        } catch {
            await stop(instance)
            throw error
        }
        return (instance.serial, instance)
    }

    /// Stops an emulator this caller started: `adb emu kill`, then SIGTERM/SIGKILL to its process
    /// group if it does not exit.
    public func stop(_ instance: EmulatorInstance, grace: Duration = .seconds(20)) async {
        logger.info("Stopping emulator", metadata: ["serial": "\(instance.serial)"])
        _ = try? await ToolRunner.capture(Adb(context: shell).device(instance.serial).emuKill(), timeout: .seconds(15))
        if let process = instance.process {
            _ = await process.teardownAndWait()
            return
        }
        let poller = Poller(timeout: grace, interval: .milliseconds(500))
        if (try? await poller.until("emulator exit") { instance.isRunning() ? nil : true }) != nil { return }
        kill(-instance.pid, SIGTERM)
        if (try? await Poller(timeout: .seconds(5), interval: .milliseconds(250)).until("emulator exit") {
            instance.isRunning() ? nil : true
        }) != nil {
            return
        }
        logger.warning("Emulator ignored SIGTERM; killing", metadata: ["serial": "\(instance.serial)"])
        kill(-instance.pid, SIGKILL)
    }

    /// Recovers a hung emulator this caller started: stop it, cold boot the same AVD on the same
    /// port, and wait for boot.
    public func recover(
        _ instance: EmulatorInstance, options: EmulatorBootOptions = .init(), timeout: Duration = .seconds(300)
    )
        async throws -> EmulatorInstance
    {
        logger.warning("Recovering emulator with a cold boot", metadata: ["avd": "\(instance.avd)"])
        await stop(instance)
        var coldBoot = options
        coldBoot.snapshot = .disabled
        coldBoot.port = instance.emulatorPort
        coldBoot.attached = instance.process != nil
        let restarted = try await start(avd: instance.avd, options: coldBoot, logPath: instance.logPath)
        do {
            try await waitUntilBooted(restarted, timeout: timeout)
        } catch {
            await stop(restarted)
            throw error
        }
        return restarted
    }

    /// The first even console port in 5554–5682 that no running emulator uses.
    func freeConsolePort(listing: [AndroidDevice]? = nil) async throws -> Int {
        let current: [AndroidDevice]
        if let listing { current = listing } else { current = try await devices.list() }
        let used = Set(current.compactMap(\.emulatorConsolePort))
        guard let port = stride(from: 5554, through: 5682, by: 2).first(where: { !used.contains($0) }) else {
            throw MobileKitError.invalidRequest("No free emulator console port between 5554 and 5682")
        }
        return port
    }
}

extension EmulatorInstance {
    var emulatorPort: Int? { Int(serial.dropFirst("emulator-".count)) }
}
