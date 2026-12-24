import MobileCore
import SwiftyShell
import Testing

@testable import MobileDevices

@Suite("PhysicalIOSDeviceManager")
struct PhysicalIOSDeviceManagerTests {
    @Test("Parses devicectl devices and drops simulators listed by newer Xcode")
    func parsesDevices() {
        let devices = PhysicalIOSDeviceManager.parseDevices(
            """
            {"result": {"devices": [
              {"identifier": "CD-1",
               "connectionProperties": {"tunnelState": "connected", "transportType": "wired"},
               "deviceProperties": {"name": "Phone", "osVersionNumber": "18.0", "developerModeStatus": "enabled"},
               "hardwareProperties": {"udid": "00008130-AAA", "platform": "iOS", "marketingName": "iPhone 15 Pro", "reality": "physical"}},
              {"identifier": "CD-2",
               "connectionProperties": {"tunnelState": "disconnected"},
               "deviceProperties": {"name": "Watch"},
               "hardwareProperties": {"udid": "W", "platform": "watchOS"}},
              {"identifier": "CD-3",
               "connectionProperties": {"tunnelState": "connected"},
               "deviceProperties": {"name": "iPhone 16"},
               "hardwareProperties": {"udid": "SIM", "platform": "iOS", "reality": "simulated"}}
            ]}}
            """)
        #expect(devices.map(\.udid) == ["00008130-AAA", "W"])
        #expect(devices[0].isConnected)
        #expect(devices[0].developerModeEnabled == true)
        #expect(devices[0].model == "iPhone 15 Pro")
        #expect(devices[1].isConnected == false)
        #expect(devices[1].platform == "watchOS")
    }

    @Test(
        "Finds a running app by where it is installed, not by its bundle id's last word",
        arguments: [("com.example.ios", 412), ("com.example.Music", 513), ("com.example.stopped", nil), ("com.example.absent", nil)]
            as [(String, Int32?)])
    func runningProcessID(bundleID: String, expected: Int32?) async throws {
        #expect(try await manager(processes: Self.processes).runningProcessID(bundleID: bundleID, on: "U") == expected)
    }

    @Test("A process list without executables is not taken for an app that is not running")
    func noExecutables() async throws {
        let manager = manager(processes: #"{"processIdentifier": 1}, {"processIdentifier": 258}"#)
        await #expect(throws: MobileKitError.self) { try await manager.runningProcessID(bundleID: "com.example.ios", on: "U") }
    }

    /// `Acme.app` is `com.example.ios`; a system `Music.app` shares the last word of `com.example.Music`.
    private static let processes = """
        {"processIdentifier": 311, "executable": "file:///Applications/Music.app/Music"},
        {"processIdentifier": 411, "executable": "file:///private/var/containers/Bundle/Application/1A2B/Acme.app/PlugIns/W.appex/W"},
        {"processIdentifier": 412, "executable": "file:///private/var/containers/Bundle/Application/1A2B/Acme.app/Acme"},
        {"processIdentifier": 513, "executable": "file:///private/var/containers/Bundle/Application/3C4D/My%20Player.app/Player"}
        """

    private func manager(processes: String) -> PhysicalIOSDeviceManager {
        PhysicalIOSDeviceManager(
            shell: ShellContext(
                executor: MockExecutor { command, _ in
                    let result =
                        command.arguments.contains("apps")
                        ? """
                        {"apps": [
                          {"bundleIdentifier": "com.example.ios", "url": "file:///var/containers/Bundle/Application/1A2B/Acme.app/"},
                          {"bundleIdentifier": "com.example.Music",
                           "url": "file:///private/var/containers/Bundle/Application/3C4D/My%20Player.app/"},
                          {"bundleIdentifier": "com.example.stopped", "url": "file:///var/containers/Bundle/Application/5E6F/Stopped.app/"}
                        ]}
                        """ : #"{"runningProcesses": [\#(processes)]}"#
                    return ShellOutput(stdout: #"{"info": {"outcome": "success"}, "result": \#(result)}"#, exitCode: 0)
                }))
    }
}
