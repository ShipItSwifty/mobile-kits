import Foundation
import MobileCore
import TestCommons
import Testing

@testable import MobileProject

/// A project given to both detectors, and the framework both must report.
struct FrameworkCase: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var files: [String: String]
    var expected: AppFramework

    private static let catalog = """
        [plugins]
        android-application = { id = "com.android.application", version = "8.7.0" }
        kotlin-multiplatform = { id = "org.jetbrains.kotlin.multiplatform", version = "2.1.0" }
        """

    static let all: [FrameworkCase] = [
        .init(
            testDescription: "a library whose name starts with kotlin-multiplatform",
            files: [
                "settings.gradle.kts": #"include(":app")"#,
                "app/build.gradle.kts": """
                plugins { id("com.android.application"); kotlin("android") }
                dependencies { implementation("com.example:kotlin-multiplatform-settings:1.0.0") }
                """,
            ], expected: .native),
        .init(
            testDescription: "a commented-out multiplatform plugin",
            files: [
                "settings.gradle.kts": #"include(":app")"#,
                "app/build.gradle.kts": "plugins {\n  id(\"com.android.application\")\n  // kotlin(\"multiplatform\")\n}",
            ], expected: .native),
        .init(
            testDescription: "a catalog entry no module applies",
            files: [
                "settings.gradle.kts": #"include(":app")"#, "gradle/libs.versions.toml": catalog,
                "build.gradle.kts": "plugins { alias(libs.plugins.kotlin.multiplatform) apply false }",
                "app/build.gradle.kts": "plugins { alias(libs.plugins.android.application) }",
            ], expected: .native),
        .init(
            testDescription: "a nested module that applies the plugin through its alias",
            files: [
                "settings.gradle.kts": "include(\n  \":app\",\n  \":core:shared\",\n)", "gradle/libs.versions.toml": catalog,
                "app/build.gradle.kts": "plugins { alias(libs.plugins.android.application) }",
                "core/shared/build.gradle.kts": "plugins { alias(libs.plugins.kotlin.multiplatform) }",
            ], expected: .kmp),
        .init(
            testDescription: "a module configured by a convention plugin",
            files: [
                "settings.gradle.kts": #"include(":shared")"#, "shared/build.gradle.kts": #"plugins { id("example.library") }"#,
                "shared/src/commonMain/kotlin/A.kt": "",
            ], expected: .kmp),
        .init(
            testDescription: "a Flutter plugin package",
            files: [
                "pubspec.yaml": "name: a\ndependencies:\n  flutter:\n    sdk: flutter\nflutter:\n  plugin:\n    platforms:\n",
                "ios/A.podspec": "", "a.xcodeproj/project.pbxproj": "",
            ], expected: .native),
        .init(
            testDescription: "a Flutter app without a flutter section",
            files: ["pubspec.yaml": "name: a\ndependencies:\n  flutter:\n    sdk: flutter\n", "lib/main.dart": "void main() {}"],
            expected: .flutter),
        .init(testDescription: "an Expo app", files: ["package.json": #"{"dependencies": {"expo": "~52.0.0"}}"#], expected: .reactNative),
        .init(
            testDescription: "a native app with a vendored SDK's React Native binding",
            files: [
                "App.xcodeproj/project.pbxproj": "",
                "ThirdParty/SDK/react-native/package.json": #"{"dependencies": {"react-native": "0.76.0"}}"#,
                "Tools/package.json": #"{"devDependencies": {"react-native": "0.76.0"}}"#,
            ], expected: .native),
    ]
}

@Suite("Framework rules")
struct FrameworkRulesTests {
    private func write(_ files: [String: String], in root: URL) throws {
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
    }

    @Test("Both detectors agree", arguments: FrameworkCase.all)
    func detectorsAgree(project: FrameworkCase) throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        try write(project.files, in: scratch.url)
        #expect((FrameworkDetector.detect(in: scratch.url.path) ?? .native) == project.expected)
        #expect(RepositoryInspector().inspect(scratch.url.path).primaryFramework == project.expected)
    }

    @Test("Module facts resolve aliases, ignore comments, follow projectDir, and take the default configuration's id")
    func gradleFacts() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        try write(
            [
                "settings.gradle.kts": """
                include(":composeApp")
                // include(":legacy")
                project(":composeApp").projectDir = file("mobile/app")
                """,
                "gradle/libs.versions.toml": """
                [plugins]
                androidApplication = { id = "com.android.application", version.ref = "agp" }
                kotlinMultiplatform = { id = "org.jetbrains.kotlin.multiplatform", version.ref = "kotlin" }
                """,
                "mobile/app/build.gradle.kts": """
                plugins {
                    alias(libs.plugins.kotlinMultiplatform)
                    alias(libs.plugins.androidApplication)
                }
                android {
                    namespace = "com.example.app"
                    productFlavors { create("free") { applicationId = "com.example.free" } }
                    defaultConfig { applicationId = "com.example.app" }
                }
                """,
            ], in: scratch.url)
        let modules = RepositoryInspector().inspect(scratch.url.path).gradleModules
        #expect(modules.map(\.path) == [":composeApp"])
        let module = try #require(modules.first)
        #expect(module.directory == "mobile/app")
        #expect(module.appliesKotlinMultiplatform && module.appliesAndroidApplication && !module.appliesAndroidLibrary)
        #expect(module.applicationID == "com.example.app")
        #expect(module.testApplicationID == "com.example.app.test")
    }

    @Test("A root reached through a symbolic link is inspected with the right relative paths")
    func symbolicLink() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let real = scratch.url.appendingPathComponent("a-long-real-directory-name")
        try write(
            [
                "App.xcodeproj/project.pbxproj": "", "AppUITests/AppUITests.swift": "import XCTest\nlet app = XCUIApplication()\n",
            ], in: real)
        let link = scratch.url.appendingPathComponent("l")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let inspection = RepositoryInspector().inspect(link.path)
        #expect(inspection.root == link.path)
        #expect(inspection.xcodeProjects == ["App.xcodeproj"])
        #expect(inspection.testDirectories == ["AppUITests"])
        #expect(UITestHarnessInspector().index(link.path).files == ["AppUITests/AppUITests.swift"])
    }

    @Test("Finding nothing is a stated limitation")
    func nothingFound() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        #expect(!RepositoryInspector().inspect(scratch.url.path).limitations.isEmpty)
        #expect(!RepositoryInspector().inspect(scratch.url.path + "/missing").limitations.isEmpty)
    }
}
