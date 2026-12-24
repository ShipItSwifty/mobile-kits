import Foundation
import MobileCore
import SwiftyShell
import Synchronization
import TestCommons
import Testing

@testable import MobileDevices

@Suite("Emulator ownership")
struct EmulatorOwnershipTests {
    private static func isKill(_ arguments: [String]) -> Bool { arguments.suffix(2) == ["emu", "kill"] }

    private func manager(_ executor: MockExecutor, ports: EmulatorPorts) -> AndroidEmulatorManager {
        let shell = ShellContext(executor: executor)
        let devices = AndroidDeviceManager(shell: shell) { Poller(timeout: $0, interval: .milliseconds(1)) }
        return AndroidEmulatorManager(shell: shell, devices: devices, ports: ports)
    }

    @Test("Two starts before adb lists either emulator get different ports")
    func concurrentStarts() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let ports = EmulatorPorts(directory: scratch.url, isInUse: { $0 == 5554 })
        let executor = MockExecutor(stdout: "List of devices attached\n")
        let options = EmulatorBootOptions(attached: true)
        // Separate managers, as two processes on one host would have.
        let first = try await manager(executor, ports: ports).start(avd: "A", options: options)
        let second = try await manager(executor, ports: ports).start(avd: "B", options: options)
        #expect([first.serial, second.serial] == ["emulator-5556", "emulator-5558"], "5554 already has a listener")
        withExtendedLifetime((first, second)) {}
    }

    @Test("A reservation ends with the instance that holds it")
    func reservationLifetime() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        var held = EmulatorPortReservation(port: 5554, directory: scratch.url)
        #expect(held?.port == 5554)
        #expect(EmulatorPortReservation(port: 5554, directory: scratch.url) == nil)
        held = nil
        #expect(EmulatorPortReservation(port: 5554, directory: scratch.url) != nil)
    }

    @Test("With every port taken the start fails instead of guessing")
    func noFreePort() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let ports = EmulatorPorts(directory: scratch.url, isInUse: { _ in true })
        #expect(throws: MobileKitError.self) { try ports.reserve(excluding: []) }
    }

    @Test("Boot refuses a serial that another AVD answers on, and does not kill that emulator")
    func otherAVDAnswers() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let executor = MockExecutor { command, _ in
            let arguments = command.arguments
            if arguments.contains("devices") { return ShellOutput(stdout: "List of devices attached\n", exitCode: 0) }
            if arguments.contains("getprop") { return ShellOutput(stdout: "1\n", exitCode: 0) }
            if arguments.suffix(3) == ["emu", "avd", "name"] { return ShellOutput(stdout: "Other_AVD\nOK\n", exitCode: 0) }
            return ShellOutput(exitCode: 0)
        }
        let manager = manager(executor, ports: EmulatorPorts(directory: scratch.url, isInUse: { _ in false }))
        await #expect(throws: MobileKitError.self) {
            try await manager.boot(avd: "Pixel", options: EmulatorBootOptions(attached: true), timeout: .seconds(5))
        }
        #expect(!executor.recordedCommands.contains { Self.isKill($0.arguments) })
    }

    @Test("Stopping an emulator whose process already exited leaves its old serial alone")
    func stopExited() async throws {
        let executor = MockExecutor(stdout: "")
        let instance = EmulatorInstance(avd: "Pixel", serial: "emulator-5554", pid: try exitedProcessID())
        await AndroidEmulatorManager(shell: ShellContext(executor: executor)).stop(instance)
        #expect(!executor.recordedCommands.contains { Self.isKill($0.arguments) })
    }

    @Test("A process of another user is alive whether or not the instance is attached")
    func unsignalableProcess() {
        let attached = EmulatorInstance(avd: "A", serial: "emulator-5554", pid: 1, process: MockSpawnedProcess())
        let detached = EmulatorInstance(avd: "A", serial: "emulator-5554", pid: 1)
        #expect(attached.liveness() == .running)
        #expect(detached.liveness() == .running)
    }

    @Test("The start time of a live process is known and stable; an exited one has none")
    func startTime() throws {
        let own = try #require(ProcessIdentity.startTime(of: getpid()))
        #expect(own == ProcessIdentity.startTime(of: getpid()))
        #expect(own < Date().addingTimeInterval(2) && own > Date().addingTimeInterval(-86_400))
        #expect(ProcessIdentity.startTime(of: try exitedProcessID()) == nil)
    }
}

@Suite("am start failures")
struct ActivityStartTests {
    /// `am start -n com.example.app/.Missing`, as an API 35 emulator prints it.
    static let missingActivity = """
        Starting: Intent { cmp=com.example.app/.Missing }
        Error type 3
        Error: Activity class {com.example.app/com.example.app.Missing} does not exist.

        """

    @Test("An error am start prints is a failure even with exit 0", arguments: ["activity", "options", "url"])
    func reportedError(call: String) async throws {
        let manager = AndroidDeviceManager(shell: ShellContext(executor: MockExecutor(stdout: Self.missingActivity)))
        await #expect(throws: MobileKitError.self) {
            switch call {
            case "activity": try await manager.launch(package: "com.example.app", on: "S", activity: ".Missing")
            case "options": try await manager.launch(package: "com.example.app", on: "S", options: .init(activity: ".Missing"))
            default: try await manager.openURL("example://missing", on: "S")
            }
        }
    }

    @Test("Bringing a running activity forward only warns")
    func warning() async throws {
        let output = """
            Starting: Intent { cmp=com.example.app/.Main }
            Warning: Activity not started, intent has been delivered to currently running top-most instance.
            """
        let executor = MockExecutor(stdout: output)
        let manager = AndroidDeviceManager(shell: ShellContext(executor: executor))
        try await manager.launch(package: "com.example.app", on: "S", activity: "com.example.app/com.example.other.Main")
        let arguments = try #require(executor.recordedCommands.last?.arguments)
        #expect(arguments.contains("com.example.app/com.example.other.Main"), "A full component is not prefixed again")
    }

    @Test("Environment values are not part of a launch failure")
    func redacted() async throws {
        let executor = MockExecutor { _, _ in ShellOutput(stderr: "bad extra s3cr3t-value", exitCode: 1) }
        let manager = AndroidDeviceManager(shell: ShellContext(executor: executor))
        do {
            try await manager.launch(
                package: "com.example.app", on: "S",
                options: .init(activity: ".Main", environment: ["API_TOKEN": "s3cr3t-value"], forceStopFirst: false))
            Issue.record("The launch should fail")
        } catch {
            #expect(!"\(error) \(error.localizedDescription)".contains("s3cr3t-value"))
            #expect("\(error)".contains("API_TOKEN"))
        }
    }
}

@Suite("Simulator boot ownership")
struct SimulatorBootOwnershipTests {
    @Test("A simulator this call booted is shut down when the wait fails, even when cancelled", arguments: [false, true])
    func failedWait(cancelled: Bool) async throws {
        let executor = MockExecutor { command, _ in
            guard command.arguments.contains("bootstatus") else { return ShellOutput(exitCode: 0) }
            if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            return ShellOutput(stderr: "failed", exitCode: 1)
        }
        await #expect(throws: (any Error).self) { try await SimulatorManager(shell: ShellContext(executor: executor)).boot("U") }
        #expect(executor.recordedCommands.last?.arguments == ["simctl", "shutdown", "U"])
    }

    @Test("A simulator someone else booted is left running when the wait fails")
    func failedWaitForOther() async throws {
        let executor = MockExecutor { command, _ in
            command.arguments.contains("boot")
                ? ShellOutput(stderr: "Unable to boot device in current state: Booted", exitCode: 149)
                : ShellOutput(stderr: "failed", exitCode: 1)
        }
        await #expect(throws: (any Error).self) { try await SimulatorManager(shell: ShellContext(executor: executor)).boot("U") }
        #expect(!executor.recordedCommands.contains { $0.arguments.contains("shutdown") })
    }

    @Test("Waiting never boots a simulator")
    func waitOnly() async throws {
        let executor = MockExecutor(stdout: "")
        try await SimulatorManager(shell: ShellContext(executor: executor)).waitUntilBooted("U")
        #expect(executor.recordedCommands.map(\.arguments) == [["simctl", "bootstatus", "U"]])
    }
}
