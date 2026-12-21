import MobileCore
import SwiftyShell
import Testing

@testable import MobileBuild

@Suite("DestinationDiscovery")
struct DestinationDiscoveryTests {
    private static let output = """
        Available destinations for the "ExampleApp" scheme:
            { platform:iOS, id:dvtdevice-DVTiPhonePlaceholder-iphoneos:placeholder, name:Any iOS Device }
            { platform:iOS Simulator, id:EFGH-5678, OS:18.2, name:iPhone 16 }
            { platform:iOS, id:00008110-0012345600AA001E, name:Example iPhone }

        Ineligible destinations for the "ExampleApp" scheme:
            { platform:iOS Simulator, id:BAD-ID, OS:17.0, name:iPhone 15, error:device unavailable }
        """

    @Test("Runs -showdestinations for the scheme in the workspace and leaves out generic destinations")
    func discovers() async throws {
        let executor = MockExecutor { _, _ in ShellOutput(stdout: Self.output, exitCode: 0) }
        let destinations = try await DestinationDiscovery(shell: ShellContext(executor: executor))
            .availableDestinations(scheme: "ExampleApp", workspace: "ExampleApp.xcworkspace", project: "ExampleApp.xcodeproj")
        #expect(destinations.map(\.name) == ["iPhone 16", "Example iPhone"])
        #expect(destinations.first?.specifier.value == "platform=iOS Simulator,id=EFGH-5678")
        let command = try #require(executor.recordedCommands.first)
        #expect(command.executableName == "xcodebuild")
        #expect(
            command.arguments == ["-workspace", "ExampleApp.xcworkspace", "-scheme", "ExampleApp", "-quiet", "-showdestinations"])
    }

    @Test("Generic destinations are kept on request, and a project is used without a workspace")
    func includesGeneric() async throws {
        let executor = MockExecutor { _, _ in ShellOutput(stdout: Self.output, exitCode: 0) }
        let destinations = try await DestinationDiscovery(shell: ShellContext(executor: executor))
            .availableDestinations(scheme: "ExampleApp", project: "ExampleApp.xcodeproj", includeGeneric: true)
        #expect(destinations.count == 3)
        #expect(destinations.contains { $0.isGeneric })
        #expect(executor.recordedCommands.first?.arguments.starts(with: ["-project", "ExampleApp.xcodeproj"]) == true)
    }

    @Test("Simulators come first, each group sorted by name, and same-named destinations keep xcodebuild's order")
    func ordering() async throws {
        let output = """
            Available destinations for the "ExampleApp" scheme:
                { platform:macOS, arch:arm64, variant:Mac Catalyst, id:MAC-1, name:My Mac }
                { platform:iOS, id:DEVICE-2, name:Zed iPhone }
                { platform:iOS Simulator, arch:arm64, id:SIM-B2, OS:26.0, name:iPhone 17 }
                { platform:iOS, id:DEVICE-1, name:Ada iPhone }
                { platform:iOS Simulator, arch:arm64, id:SIM-A, OS:26.0, name:iPad Air }
                { platform:iOS Simulator, arch:arm64, id:SIM-B1, OS:18.2, name:iPhone 17 }
                { platform:macOS, arch:arm64, id:MAC-1, name:My Mac }
            """
        let executor = MockExecutor { _, _ in ShellOutput(stdout: output, exitCode: 0) }
        let destinations = try await DestinationDiscovery(shell: ShellContext(executor: executor)).availableDestinations(
            scheme: "ExampleApp")
        #expect(destinations.map(\.udid) == ["SIM-A", "SIM-B2", "SIM-B1", "DEVICE-1", "MAC-1", "MAC-1", "DEVICE-2"])
        #expect(destinations[4].specifier.value == "platform=macOS,arch=arm64,variant=Mac Catalyst,id=MAC-1")
        #expect(destinations[5].specifier.value == "platform=macOS,arch=arm64,id=MAC-1")
        #expect(destinations.first?.platform == .iOSSimulator)
    }

    @Test("Generic destinations include rows with no identifier, such as Any Mac")
    func genericWithoutIdentifier() async throws {
        let output = """
                { platform:macOS, name:Any Mac }
                { platform:iOS Simulator, id:dvtdevice-DVTiOSDeviceSimulatorPlaceholder-iphonesimulator:placeholder, name:Any iOS Simulator Device }
                { platform:macOS, arch:arm64, id:MAC-1, name:My Mac }
            """
        let executor = MockExecutor { _, _ in ShellOutput(stdout: output, exitCode: 0) }
        let discovery = DestinationDiscovery(shell: ShellContext(executor: executor))
        #expect(try await discovery.availableDestinations(scheme: "ExampleApp").map(\.name) == ["My Mac"])
        let all = try await discovery.availableDestinations(scheme: "ExampleApp", includeGeneric: true)
        #expect(all.map(\.name) == ["Any iOS Simulator Device", "Any Mac", "My Mac"])
        #expect(all[1].specifier.value == "generic/platform=macOS")
    }

    @Test("A non-zero exit that still lists destinations returns them")
    func failedExitWithDestinations() async throws {
        let executor = MockExecutor { _, _ in ShellOutput(stdout: "", stderr: Self.output, exitCode: 1) }
        let destinations = try await DestinationDiscovery(shell: ShellContext(executor: executor))
            .availableDestinations(scheme: "ExampleApp")
        #expect(destinations.map(\.name) == ["iPhone 16", "Example iPhone"])
    }

    @Test("A non-zero exit with no matching destination throws commandFailed")
    func failedExitWithoutDestinations() async throws {
        let stderr = """
            xcodebuild: error: The workspace named "ExampleApp" does not contain a scheme named "Missing".
                { platform:iOS, id:dvtdevice-DVTiPhonePlaceholder-iphoneos:placeholder, name:Any iOS Device }
            """
        let executor = MockExecutor { _, _ in ShellOutput(stdout: "", stderr: stderr, exitCode: 1) }
        do {
            _ = try await DestinationDiscovery(shell: ShellContext(executor: executor)).availableDestinations(scheme: "Missing")
            Issue.record("expected a failure")
        } catch MobileKitError.commandFailed(let command, let exitCode, let output) {
            #expect(command == ["xcodebuild", "-scheme", "Missing", "-quiet", "-showdestinations"])
            #expect(exitCode == 1)
            #expect(output.contains("does not contain a scheme"))
        }
    }
}
