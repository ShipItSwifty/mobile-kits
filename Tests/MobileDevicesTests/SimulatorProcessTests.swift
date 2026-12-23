import MobileCore
import SwiftyShell
import Synchronization
import Testing

@testable import MobileDevices

@Suite("Simulator test-run processes")
struct SimulatorProcessTests {
    static let udid = "11111111-2222-3333-4444-555555555555"

    @Test(
        "Recognizes xcodebuild test runs that name the simulator",
        arguments: [
            "xcodebuild test -scheme App -destination id=\(udid)",
            "/usr/bin/xcodebuild -destination platform=iOS Simulator,id=\(udid) test",
            "/usr/bin/xcodebuild test-without-building -destination platform=iOS Simulator,id=\(udid),arch=arm64",
            "xcrun xcodebuild test -destination id=\(udid.lowercased())",
        ])
    func recognizesTestRuns(commandLine: String) {
        #expect(SimulatorManager.isXcodebuildTestRun(commandLine, udid: Self.udid))
    }

    @Test(
        "Ignores other processes",
        arguments: [
            "xcodebuild build -destination id=\(udid)",
            "xcodebuild build-for-testing -destination id=\(udid)",
            "xcodebuild test -destination id=99999999-2222-3333-4444-555555555555",
            "xcodebuild test -destination id=\(udid)0",
            "xcodebuild test -destination name=Phone -derivedDataPath /tmp/\(udid)",
            "swift test id=\(udid)",
        ])
    func ignoresOtherProcesses(commandLine: String) {
        #expect(!SimulatorManager.isXcodebuildTestRun(commandLine, udid: Self.udid))
    }

    @Test("Lists processes untruncated and returns only the matching runs")
    func listsMatchingRuns() async throws {
        let commands = Mutex<[[String]]>([])
        let listing = """
                1 /sbin/launchd
              420 /usr/bin/xcodebuild test -destination id=\(Self.udid)
              421 /usr/bin/xcodebuild build -destination id=\(Self.udid)
            not a process line
            """
        let executor = MockExecutor { command, _ in
            commands.withLock { $0.append([command.executableName] + command.arguments) }
            return .init(stdout: listing, stderr: "", exitCode: 0)
        }
        let runs = try await SimulatorManager(shell: ShellContext(executor: executor))
            .xcodebuildTestRuns(udid: Self.udid)
        #expect(
            runs == [HostProcess(processIdentifier: 420, commandLine: "/usr/bin/xcodebuild test -destination id=\(Self.udid)")])
        #expect(commands.withLock { $0 } == [["ps", "-axww", "-o", "pid=,args="]])
    }

    @Test("A failed process listing is an error, not an empty result")
    func failedListing() async {
        let executor = MockExecutor { _, _ in .init(stdout: "", stderr: "denied", exitCode: 1) }
        await #expect(throws: (any Error).self) {
            _ = try await SimulatorManager(shell: ShellContext(executor: executor)).xcodebuildTestRuns(udid: Self.udid)
        }
    }
}
