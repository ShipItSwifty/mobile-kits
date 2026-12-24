import Foundation
import GradleKit
import MobileCore
import SwiftyShell
import TestCommons
import Testing

@testable import MobileBuild

@Suite("Build artifact accuracy")
struct BuildArtifactAccuracyTests {
    private static let yesterday = Date(timeIntervalSinceNow: -86_400)

    private func write(_ url: URL, _ text: String = "", modified: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
    }

    /// An APK with its metadata, laid out as AGP does.
    private func writeAPK(_ root: URL, _ path: String, variant: String, modified: Date? = nil) throws {
        let directory = root.appendingPathComponent("app/build/outputs/apk/\(path)")
        try write(directory.appendingPathComponent("\(variant).apk"), modified: modified)
        try write(
            directory.appendingPathComponent("output-metadata.json"),
            #"{"variantName":"\#(variant)","elements":[{"outputFile":"\#(variant).apk"}]}"#, modified: modified)
    }

    private func outputs(_ root: URL, _ task: String, since: Date = Date()) -> (names: [String], diagnostics: [String]) {
        let found = GradleBuilder.outputs(projectDirectory: root.path, modules: ["app"], modifiedSince: since, tasks: [GradleTask(task)])
        return (found.artifacts.map { ($0.path as NSString).lastPathComponent }, found.diagnostics)
    }

    // The names a real AGP build leaves after the version, part of the bundle's name, changed from 1.9.0 to 2.0.0.
    private static let bundles = ["app-1.9.0-release.aab", "app-2.0.0-release.aab"]

    @Test("Only the bundle this build wrote is reported, not one an earlier version left beside it")
    func staleBundle() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let directory = scratch.url.appendingPathComponent("app/build/outputs/bundle/release")
        let started = Date()
        try write(directory.appendingPathComponent(Self.bundles[0]), modified: Self.yesterday)
        try write(directory.appendingPathComponent(Self.bundles[1]))
        let found = outputs(scratch.url, ":app:bundleRelease", since: started)
        #expect(found.names == [Self.bundles[1]])
        #expect(found.diagnostics.isEmpty)
    }

    @Test("When an up-to-date build wrote none of several bundles, all are reported, newest first, with a note")
    func upToDateBundles() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let directory = scratch.url.appendingPathComponent("app/build/outputs/bundle/release")
        try write(directory.appendingPathComponent(Self.bundles[0]), modified: Self.yesterday)
        try write(directory.appendingPathComponent(Self.bundles[1]), modified: Self.yesterday.addingTimeInterval(60))
        let found = outputs(scratch.url, ":app:bundleRelease")
        #expect(found.names == [Self.bundles[1], Self.bundles[0]])
        #expect(found.diagnostics.count == 1)
    }

    @Test("A build-type or flavor task reports every variant it builds and no other")
    func partialVariants() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let started = Date()
        for (flavor, type) in [("free", "Release"), ("freemium", "Release"), ("free", "Debug")] {
            try writeAPK(scratch.url, "\(flavor)/\(type.lowercased())", variant: flavor + type)
        }
        try write(scratch.url.appendingPathComponent("app/build/outputs/bundle/freeRelease/app-free-release.aab"))
        #expect(outputs(scratch.url, ":app:assembleRelease", since: started).names == ["freeRelease.apk", "freemiumRelease.apk"])
        #expect(outputs(scratch.url, ":app:assembleFree", since: started).names == ["freeDebug.apk", "freeRelease.apk"])
        #expect(outputs(scratch.url, ":app:assembleFreeRelease", since: started).names == ["freeRelease.apk"])
        #expect(outputs(scratch.url, ":app:bundleRelease", since: started).names == ["app-free-release.aab"])
    }

    @Test("Outputs that match only partly and were not written by this build are noted; a missing output is too")
    func notes() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        try writeAPK(scratch.url, "free/release", variant: "freeRelease", modified: Self.yesterday)
        #expect(outputs(scratch.url, ":app:assembleRelease").diagnostics.count == 1)
        #expect(outputs(scratch.url, ":app:assembleFreeRelease").diagnostics.isEmpty, "an up-to-date build is normal")
        let missing = outputs(scratch.url, ":app:assembleStaging")
        #expect(missing.names.isEmpty)
        #expect(missing.diagnostics == ["No output of :app:assembleStaging was found"])
    }

    @Test("Building only the instrumentation APK does not report the app's APK")
    func instrumentationOnly() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        try writeAPK(scratch.url, "debug", variant: "debug", modified: Self.yesterday)
        try writeAPK(scratch.url, "androidTest/debug", variant: "debugAndroidTest")
        #expect(outputs(scratch.url, ":app:assembleDebugAndroidTest").names == ["debugAndroidTest.apk"])
        #expect(outputs(scratch.url, ":app:assembleAndroidTest").names == ["debugAndroidTest.apk"])
        #expect(outputs(scratch.url, ":app:assembleDebug").names == ["debug.apk"])
    }

    @Test("The result of a clean build is the build's, not the clean's")
    func cleanBuildResult() {
        let log = "** CLEAN SUCCEEDED **\n\na.swift:1:2: error: boom\n\n** BUILD FAILED **\n"
        #expect(XcodeBuildLogSummary.parse(log).resultLine == "** BUILD FAILED **")
    }

    @Test("Build settings parse after output that has brackets of its own")
    func settingsPreamble() throws {
        let json = """
            Resolved source packages:
              Lib: /project/checkouts/[archive]/Lib
            [note] using the default destination
            [{"action":"build","target":"App","buildSettings":{"PRODUCT_BUNDLE_IDENTIFIER":"com.example.app"}}]
            """
        #expect(try XcodeTargetSettings.parse(json).map(\.bundleIdentifier) == ["com.example.app"])
    }

    @Test("An export reports the IPA it wrote, not one left in the directory")
    func staleIPA() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        try write(scratch.url.appendingPathComponent("Old.ipa"), modified: Self.yesterday)
        let new = scratch.url.appendingPathComponent("New.ipa")
        let executor = MockExecutor { _, _ in
            try Data().write(to: new)
            return ShellOutput(stdout: "** EXPORT SUCCEEDED **\n", exitCode: 0)
        }
        let outcome = try await XcodeBuilder(shell: ShellContext(executor: executor)).exportArchive(
            archivePath: "/tmp/A.xcarchive", exportPath: scratch.url.path, options: ExportOptions(method: "app-store-connect"))
        #expect(outcome.artifacts == [BuildArtifact(kind: .ipa, path: new.path)])
    }

    @Test("flutter build ipa names a directory; its newest IPA is the artifact")
    func flutterIPA() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        try write(scratch.url.appendingPathComponent("build/ios/ipa/Old.ipa"), modified: Self.yesterday)
        try write(scratch.url.appendingPathComponent("build/ios/ipa/Runner.ipa"))
        let log = "✓ Built build/ios/archive/Runner.xcarchive (181.3MB)\n✓ Built IPA to build/ios/ipa (22.1MB)\n"
        let artifacts = FlutterBuilder.builtArtifacts(in: log, relativeTo: scratch.url.path)
        #expect(artifacts.map(\.kind) == [.xcarchive, .ipa])
        #expect(artifacts.last?.path.hasSuffix("Runner.ipa") == true)
    }

    @Test(
        "A Kotlin framework task reports the framework it links",
        arguments: [
            ("linkReleaseFrameworkIosArm64", ["bin/iosArm64/releaseFramework/shared.framework"]),
            ("assembleSharedDebugXCFramework", ["XCFrameworks/debug/shared.xcframework"]),
            ("assembleSharedXCFramework", ["XCFrameworks/debug/shared.xcframework", "XCFrameworks/release/shared.xcframework"]),
        ])
    func kotlinFrameworks(task: String, expected: [String]) async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let build = scratch.url.appendingPathComponent("shared/build")
        for path in [
            "bin/iosArm64/debugFramework/shared.framework", "bin/iosArm64/releaseFramework/shared.framework",
            "bin/iosSimulatorArm64/releaseFramework/shared.framework", "XCFrameworks/debug/shared.xcframework",
            "XCFrameworks/release/shared.xcframework",
        ] {
            try FileManager.default.createDirectory(at: build.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let outcome = try await KMPBuilder(shell: ShellContext(executor: MockExecutor(stdout: "BUILD SUCCESSFUL\n")))
            .buildFramework(task: task, in: GradleProject(directory: scratch.url.path))
        #expect(outcome.artifacts.map(\.path).allSatisfy { path in expected.contains { path.hasSuffix($0) } })
        #expect(outcome.artifacts.count == expected.count)
    }

    @Test("A build failure and a timeout hide property and build-setting values")
    func redactedFailures() async throws {
        let failing = MockExecutor { _, _ in ShellOutput(stdout: "BUILD FAILED\n", exitCode: 1) }
        let project = GradleProject(directory: "/project", properties: ["storePassword": "EXAMPLE-VALUE"])
        do {
            _ = try await GradleBuilder(shell: ShellContext(executor: failing)).bundle(module: "app", in: project)
            Issue.record("The build should fail")
        } catch let failure as BuildFailure {
            #expect(failure.command.contains("-PstorePassword=<redacted>"))
        }
        #expect(failing.recordedCommands.first?.arguments.contains("-PstorePassword=EXAMPLE-VALUE") == true, "Gradle gets the real value")
        let hung = MockExecutor { command, _ in
            throw ShellError.timeout(
                command: CommandSnapshot(command), duration: .seconds(5), partialOutput: ShellOutput(stdout: "", exitCode: 0))
        }
        do {
            _ = try await XcodeBuilder(shell: ShellContext(executor: hung), timeout: .seconds(5))
                .build(XcodeBuildRequest(scheme: "App", buildSettings: ["API_TOKEN": "EXAMPLE-VALUE"]), productDiscovery: .skip)
            Issue.record("The build should time out")
        } catch {
            #expect(!"\(error) \(error.localizedDescription)".contains("EXAMPLE-VALUE"))
        }
    }
}
