import Foundation
import MobileCore
import SwiftyShell
import Synchronization
import Testing

@testable import MobileBuild

@Suite("SigningInspector command lines")
struct SigningInspectorCommandLineTests {
    @Test("verify checks deeply and strictly at verbosity 2 and ends the options before the path")
    func verify() async throws {
        let executor = MockExecutor { _, _ in ShellOutput(stderr: "/p/App.app: valid on disk\n", exitCode: 0) }
        let result = try await SigningInspector(shell: ShellContext(executor: executor)).verify("/p/App.app")
        #expect(result.valid)
        #expect(result.detail == "/p/App.app: valid on disk")
        let command = try #require(executor.recordedCommands.first)
        #expect(command.executableName == "codesign")
        #expect(command.arguments == ["--verify", "--verbose=2", "--deep", "--strict=all", "--", "/p/App.app"])
    }

    @Test("A signature that does not verify is reported, not thrown")
    func verifyInvalid() async throws {
        let executor = MockExecutor { _, _ in ShellOutput(stderr: "a sealed resource is missing or invalid\n", exitCode: 1) }
        let result = try await SigningInspector(shell: ShellContext(executor: executor)).verify("-odd.app")
        #expect(!result.valid)
        #expect(executor.recordedCommands.first?.arguments.suffix(2) == ["--", "-odd.app"])
    }

    @Test("signingIdentity displays at verbosity 4 and reads the team and authorities")
    func signingIdentity() async throws {
        let stderr = """
            Executable=/p/App.app/App
            Authority=Apple Development: Example (ABCDE12345)
            Authority=Apple Worldwide Developer Relations Certification Authority
            TeamIdentifier=TEAM123456
            """
        let executor = MockExecutor { _, _ in ShellOutput(stderr: stderr, exitCode: 0) }
        let identity = try await SigningInspector(shell: ShellContext(executor: executor)).signingIdentity(of: "/p/App.app")
        #expect(identity.teamID == "TEAM123456")
        #expect(identity.authorities.count == 2)
        #expect(executor.recordedCommands.first?.arguments == ["--display", "--verbose=4", "--", "/p/App.app"])
    }

    @Test("entitlements writes the XML plist to standard output and parses it")
    func entitlements() async throws {
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict><key>get-task-allow</key><true/></dict></plist>
            """
        let executor = MockExecutor { _, _ in ShellOutput(stdout: plist, exitCode: 0) }
        let entitlements = try await SigningInspector(shell: ShellContext(executor: executor)).entitlements(of: "/p/App.app")
        #expect(entitlements["get-task-allow"] as? Bool == true)
        #expect(executor.recordedCommands.first?.arguments == ["--display", "--entitlements", "-", "--xml", "--", "/p/App.app"])
    }
}

@Suite("XcodeBuilder export command line")
struct XcodeBuilderExportCommandLineTests {
    @Test("Additional export options reach xcodebuild unchanged, after the export arguments")
    func exportPassesOptions() async throws {
        let executor = MockExecutor { _, _ in ShellOutput(stdout: "", stderr: "", exitCode: 0) }
        _ = try await XcodeBuilder(shell: ShellContext(executor: executor))
            .exportArchive(
                archivePath: "/tmp/A.xcarchive", exportPath: "/tmp/does-not-exist-export",
                options: ExportOptions(method: "app-store-connect"),
                additionalOptions: [
                    .allowProvisioningUpdates, .authenticationKeyPath("/keys/AuthKey.p8"), .authenticationKeyID("KEY123"),
                    .authenticationKeyIssuerID("ISSUER-1"),
                ])
        let command = try #require(executor.recordedCommands.first)
        #expect(command.executableName == "xcodebuild")
        let plist = try #require(command.arguments.firstIndex(of: "-exportOptionsPlist").map { command.arguments[$0 + 1] })
        #expect(plist.hasSuffix(".plist"))
        #expect(
            command.arguments == [
                "-exportArchive", "-archivePath", "/tmp/A.xcarchive", "-exportPath", "/tmp/does-not-exist-export",
                "-exportOptionsPlist", plist, "-allowProvisioningUpdates", "-authenticationKeyPath", "/keys/AuthKey.p8",
                "-authenticationKeyID", "KEY123", "-authenticationKeyIssuerID", "ISSUER-1",
            ])
        #expect(!FileManager.default.fileExists(atPath: plist), "the temporary export options plist is removed")
    }

    @Test("A scheme or derived data path, which -exportArchive rejects, is left out")
    func exportLeavesOutRejectedOptions() async throws {
        let executor = MockExecutor { _, _ in ShellOutput(stdout: "", stderr: "", exitCode: 0) }
        _ = try await XcodeBuilder(shell: ShellContext(executor: executor))
            .exportArchive(
                archivePath: "/tmp/A.xcarchive", exportPath: "/tmp/does-not-exist-export", options: ExportOptions(method: "debugging"),
                additionalOptions: [.scheme("App"), .derivedDataPath("DD"), .allowProvisioningUpdates])
        let arguments = try #require(executor.recordedCommands.first?.arguments)
        #expect(!arguments.contains("-scheme"))
        #expect(!arguments.contains("-derivedDataPath"))
        #expect(arguments.last == "-allowProvisioningUpdates")
    }
}

@Suite("Builder command lines")
struct BuilderCommandLineTests {
    @Test("SwiftPM builds one product with --product=<name>")
    func swiftPMProduct() async throws {
        let executor = MockExecutor { _, _ in ShellOutput(stdout: "", exitCode: 0) }
        _ = try await SwiftPMBuilder(shell: ShellContext(executor: executor)).build(packagePath: "/pkg", product: "Tool")
        let build = try #require(executor.recordedCommands.first)
        #expect(build.executableName == "swift")
        #expect(build.arguments.first == "build")
        #expect(build.arguments.contains("--product=Tool"))
        #expect(executor.recordedCommands.last?.arguments.contains("--show-bin-path") == true)
    }

    @Test("Tuist installs, then generates without opening Xcode")
    func tuistGenerate() async throws {
        let executor = MockExecutor { _, _ in ShellOutput(stdout: "", exitCode: 0) }
        try await ProjectGenerator(shell: ShellContext(executor: executor)).generate(.tuist, in: "/proj")
        let commands = executor.recordedCommands
        #expect(commands.map(\.executableName) == ["tuist", "tuist"])
        #expect(commands.first?.arguments.first == "install")
        #expect(commands.last?.arguments.starts(with: ["generate", "--no-open"]) == true)
    }

    @Test("Expo prebuild names the platform with --platform=<platform>")
    func expoPrebuild() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("expo-\(UUID().uuidString)").path
        let executor = MockExecutor { _, _ in ShellOutput(stdout: "", exitCode: 0) }
        try await ReactNativeBuilder(shell: ShellContext(executor: executor)).prebuildIfNeeded(in: directory, platform: .android)
        let command = try #require(executor.recordedCommands.first)
        #expect(command.arguments.contains("prebuild"))
        #expect(command.arguments.contains("--platform=android"))
    }
}
