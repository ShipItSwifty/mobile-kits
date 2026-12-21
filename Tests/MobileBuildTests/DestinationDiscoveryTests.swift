import MobileCore
import SwiftyShell
import Testing
import XcodeBuildKit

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

    private static let duplicateRows = """
        Available destinations for the "ExampleApp" scheme:
            { platform:macOS, arch:arm64, variant:Mac Catalyst, id:MAC-1, name:My Mac }
            { platform:macOS, arch:x86_64, variant:Mac Catalyst, id:MAC-1, name:My Mac }
            { platform:macOS, arch:arm64, variant:Designed for [iPad,iPhone], id:MAC-1, name:My Mac }
            { platform:macOS, arch:arm64, id:MAC-1, name:My Mac }
            { platform:macOS, arch:x86_64, id:MAC-1, name:My Mac }
            { platform:iOS Simulator, arch:arm64, id:SIM-1, OS:26.0, name:iPhone 17 }
            { platform:iOS Simulator, arch:x86_64, id:SIM-1, OS:26.0, name:iPhone 17 }
            { platform:iOS Simulator, arch:arm64, id:SIM-2, OS:18.2, name:iPhone 17 }
            { platform:iOS, id:DEVICE-1, name:Ada iPhone }
            { platform:macOS, name:Any Mac }
        """

    private static func discover(
        _ output: String, collapsingVariants: Bool, includeGeneric: Bool = false
    ) async throws -> [XcodeBuildDestination] {
        let executor = MockExecutor { _, _ in ShellOutput(stdout: output, exitCode: 0) }
        return try await DestinationDiscovery(shell: ShellContext(executor: executor)).availableDestinations(
            scheme: "ExampleApp", includeGeneric: includeGeneric, collapsingVariants: collapsingVariants)
    }

    @Test("Without collapsing, every row with the same identifier is returned")
    func keepsDuplicateRowsByDefault() async throws {
        let destinations = try await Self.discover(Self.duplicateRows, collapsingVariants: false)
        #expect(destinations.map(\.udid) == ["SIM-1", "SIM-1", "SIM-2", "DEVICE-1", "MAC-1", "MAC-1", "MAC-1", "MAC-1", "MAC-1"])
    }

    @Test("Collapsing keeps one row per identifier: duplicate architectures merge and the native Mac row wins")
    func collapsesArchitecturesAndVariants() async throws {
        let destinations = try await Self.discover(Self.duplicateRows, collapsingVariants: true)
        #expect(destinations.map(\.udid) == ["SIM-1", "SIM-2", "DEVICE-1", "MAC-1"])
        let mac = try #require(destinations.last)
        #expect(mac.variant == nil)
        #expect(mac.arch == "arm64")
        #expect(mac.specifier.value == "platform=macOS,arch=arm64,id=MAC-1")
        let simulator = try #require(destinations.first)
        #expect(simulator.arch == "arm64")
        #expect(simulator.specifier.value == "platform=iOS Simulator,arch=arm64,id=SIM-1")
    }

    @Test("When every row for an identifier has a variant, the first one listed is kept")
    func keepsFirstListedWhenAllHaveVariants() async throws {
        let output = """
            { platform:macOS, arch:arm64, variant:Mac Catalyst, id:MAC-1, name:My Mac }
            { platform:macOS, arch:arm64, variant:Designed for [iPad,iPhone], id:MAC-1, name:My Mac }
            { platform:macOS, arch:x86_64, variant:Mac Catalyst, id:MAC-1, name:My Mac }
            """
        let destinations = try await Self.discover(output, collapsingVariants: true)
        #expect(destinations.count == 1)
        #expect(destinations.first?.variant == .macCatalyst)
        #expect(destinations.first?.arch == "arm64")
    }

    @Test("Same identifier on different platforms, and different identifiers, are not merged")
    func distinctIdentifiersStay() async throws {
        let output = """
            { platform:iOS Simulator, arch:arm64, id:SHARED, OS:26.0, name:iPhone 17 }
            { platform:tvOS Simulator, arch:arm64, id:SHARED, OS:26.0, name:Apple TV }
            { platform:iOS Simulator, arch:arm64, id:OTHER, OS:26.0, name:iPhone 17 }
            """
        let destinations = try await Self.discover(output, collapsingVariants: true)
        #expect(destinations.map(\.name).sorted() == ["Apple TV", "iPhone 17", "iPhone 17"])
        #expect(destinations.count == 3)
    }

    @Test("Generic destinations have no identifier to collapse on and are kept")
    func genericRowsAreNotCollapsed() async throws {
        let destinations = try await Self.discover(Self.duplicateRows, collapsingVariants: true, includeGeneric: true)
        #expect(destinations.map(\.name).contains("Any Mac"))
        #expect(destinations.count == 5)
        let genericRows = """
            { platform:macOS, name:Any Mac }
            { platform:macOS, variant:Mac Catalyst, name:Any Mac }
            """
        let kept = try await Self.discover(genericRows, collapsingVariants: true, includeGeneric: true)
        #expect(kept.count == 2)
    }

    @Test("Collapsing keeps the usual ordering: simulators first, each group by name")
    func collapsedOrdering() async throws {
        let destinations = try await Self.discover(Self.duplicateRows, collapsingVariants: true)
        #expect(destinations.map(\.name) == ["iPhone 17", "iPhone 17", "Ada iPhone", "My Mac"])
        #expect(destinations.prefix(2).allSatisfy { $0.isSimulator })
    }
}
