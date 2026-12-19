import Foundation
import MobileDevices
import Testing

@testable import MobileDeviceHub

/// Fictional Device Hub copies, one per Xcode.
enum ExampleCopies {
    static let xcode = "/Applications/Xcode.app/Contents/Applications/DeviceHub.app"
    static let beta = "/Applications/Xcode-beta.app/Contents/Applications/DeviceHub.app"
    static let other = "/Applications/ExampleApp.app"

    static var facts: FakeDeviceHubHost.Facts {
        var facts = FakeDeviceHubHost.Facts()
        facts.bundles = [xcode: DeviceHubController.bundleIdentifier, beta: DeviceHubController.bundleIdentifier, other: "com.example.app"]
        facts.installed = [xcode, beta]
        return facts
    }
}

@Suite("Choosing a Device Hub copy")
struct DeviceHubChoiceTests {
    typealias Copies = ExampleCopies

    func resolve(_ facts: FakeDeviceHubHost.Facts, chosen: String?) -> DeviceHubAvailability {
        DeviceHubAvailability.resolve(
            host: FakeDeviceHubHost(facts), developerDirectory: "/Applications/Xcode.app/Contents/Developer", chosen: chosen)
    }

    @Test("A chosen copy that is running is used, even beside other copies")
    func chosenRunning() {
        var facts = Copies.facts
        let beta = DeviceHubApp(path: Copies.beta, processIdentifier: 43, version: "27.4")
        facts.running = [DeviceHubApp(path: Copies.xcode, processIdentifier: 42, version: "27.3"), beta]
        #expect(resolve(facts, chosen: nil) == .multipleCopies(facts.running.sorted { $0.path < $1.path }))
        #expect(resolve(facts, chosen: Copies.beta) == .running(beta))
        #expect(resolve(facts, chosen: Copies.beta + "/") == .running(beta))
    }

    @Test("A chosen copy is started when no copy runs, even outside the selected Xcode")
    func chosenLaunchable() {
        var facts = Copies.facts
        facts.running = []
        #expect(resolve(facts, chosen: nil) == .launchable(DeviceHubApp(path: Copies.xcode, version: "27.3")))
        let chosen = resolve(facts, chosen: Copies.beta)
        #expect(chosen == .launchable(DeviceHubApp(path: Copies.beta, version: "27.3")))
        #expect(chosen.canControl)
        #expect(chosen.candidates.isEmpty)
    }

    @Test("A chosen copy that is not running beside one that is is reported with both, not started")
    func chosenNotRunning() {
        var facts = Copies.facts
        let running = DeviceHubApp(path: Copies.xcode, processIdentifier: 42, version: "27.3")
        facts.running = [running]
        let availability = resolve(facts, chosen: Copies.beta)
        let chosen = DeviceHubApp(path: Copies.beta, version: "27.3")
        #expect(availability == .chosenCopyNotRunning(chosen: chosen, running: [running]))
        #expect(!availability.canControl)
        #expect(availability.failureKind == .multipleCopies)
        #expect(availability.candidates == [chosen, running])
    }

    @Test("A missing chosen path is an invalid copy, not a copy that is not running")
    func chosenMissing() {
        let missing = resolve(Copies.facts, chosen: "/Applications/Missing.app")
        #expect(missing == .chosenCopyInvalid(path: "/Applications/Missing.app", reason: .pathMissing))
        #expect(missing.failureKind == .invalidCopy)
        #expect(missing.invalidCopyReason == .pathMissing)
        #expect(!missing.canControl)
        #expect(missing.candidates.isEmpty)
        let error = DeviceHubError.unavailable(missing)
        #expect(error.kind.rawValue == "device_hub_invalid_copy")
        #expect(error.invalidCopyReason == .pathMissing)
        #expect(error.errorDescription == "The chosen Device Hub at /Applications/Missing.app cannot be used: nothing is at this path.")
    }

    @Test("A chosen app bundle with another bundle identifier names that identifier")
    func chosenNotDeviceHub() {
        let other = resolve(Copies.facts, chosen: Copies.other)
        let reason = DeviceHubInvalidCopyReason.notDeviceHub(bundleIdentifier: "com.example.app")
        #expect(other == .chosenCopyInvalid(path: Copies.other, reason: reason))
        #expect(other.failureKind == .invalidCopy)
        #expect(DeviceHubError.unavailable(other).invalidCopyReason == reason)
        #expect(reason.description == "its bundle identifier is com.example.app, not \(DeviceHubController.bundleIdentifier)")
    }

    @Test("A chosen path whose bundle identifier cannot be read is an unreadable bundle")
    func chosenUnreadable() {
        var facts = Copies.facts
        facts.bundles["/Applications/Folder"] = ""
        let unreadable = resolve(facts, chosen: "/Applications/Folder")
        #expect(unreadable == .chosenCopyInvalid(path: "/Applications/Folder", reason: .unreadableBundle))
        #expect(unreadable.failureKind == .invalidCopy)
        #expect(DeviceHubError.unavailable(unreadable).invalidCopyReason == .unreadableBundle)
        #expect(
            DeviceHubInvalidCopyReason.unreadableBundle.description == "it is not an app bundle, or its bundle identifier cannot be read")
    }

    @Test("Only an invalid chosen copy carries a reason")
    func reasonOnlyForInvalidCopy() {
        #expect(DeviceHubAvailability.notInstalled.invalidCopyReason == nil)
        #expect(DeviceHubAvailability.notInstalled.failureKind == .notRunning)
        #expect(DeviceHubError.launchFailed(path: Copies.beta, reason: "no").invalidCopyReason == nil)
        #expect(DeviceHubError.launchFailed(path: Copies.beta, reason: "no").kind == .notRunning)
    }

    @Test("Host checks still come first with a chosen copy")
    func hostChecksFirst() {
        var facts = Copies.facts
        facts.trusted = false
        #expect(resolve(facts, chosen: Copies.other) == .accessibilityNotGranted(hostApp: "ExampleTerminal"))
    }

    @Test("Several copies are listed as a typed list a caller can show")
    func candidatesOnError() {
        let apps = [DeviceHubApp(path: Copies.beta, processIdentifier: 43), DeviceHubApp(path: Copies.xcode, processIdentifier: 42)]
        let error = DeviceHubError.unavailable(.multipleCopies(apps))
        #expect(error.kind == .multipleCopies)
        #expect(error.candidates == apps)
        #expect(error.errorDescription?.contains("choose one") == true)
        #expect(DeviceHubError.busy(ownerPID: 1, waitedSeconds: 1).candidates.isEmpty)
    }
}

@Suite("Device Hub controller with a chosen copy")
struct DeviceHubControllerChoiceTests {
    typealias Copies = ExampleCopies

    func harness(running: [DeviceHubApp]) throws -> ControllerHarness {
        var facts = Copies.facts
        facts.running = running
        return try ControllerHarness(host: facts)
    }

    @Test("The chosen running copy is driven while another copy also runs")
    func drivesChosen() async throws {
        let harness = try harness(running: [
            DeviceHubApp(path: Copies.xcode, processIdentifier: 42), DeviceHubApp(path: Copies.beta, processIdentifier: 43),
        ])
        await #expect(throws: DeviceHubError.unavailable(.multipleCopies(harness.host.facts.running.sorted { $0.path < $1.path }))) {
            _ = try await harness.press(.closed)
        }
        #expect(harness.tree.model.presses.isEmpty)
        let chosen = harness.controller.choosing(application: Copies.beta)
        let result = try await chosen.withPoseControls(for: Example.target, deadline: harness.deadline) { try await $0.press(.closed) }
        #expect(result.report.launched == false)
        #expect(harness.tree.model.presses.map(\.udid) == [Example.fold.udid])
        #expect(harness.host.facts.launches.isEmpty)
    }

    @Test("The chosen copy is started when no copy runs")
    func startsChosen() async throws {
        let harness = try harness(running: [])
        let chosen = harness.controller.choosing(application: Copies.beta)
        let result = try await chosen.withPoseControls(for: Example.target, deadline: harness.deadline) { try await $0.press(.closed) }
        #expect(result.report.launched)
        #expect(harness.host.facts.launches == [Copies.beta])
    }

    @Test("Another running copy is reported, not pressed, and no second copy is started")
    func conflict() async throws {
        let running = DeviceHubApp(path: Copies.xcode, processIdentifier: 42, version: "27.3")
        let harness = try harness(running: [running])
        let chosen = harness.controller.choosing(application: Copies.beta)
        let expected = DeviceHubAvailability.chosenCopyNotRunning(
            chosen: DeviceHubApp(path: Copies.beta, version: "27.3"), running: [running])
        #expect(await chosen.availability() == expected)
        await #expect(throws: DeviceHubError.unavailable(expected)) {
            _ = try await chosen.withPoseControls(for: Example.target, deadline: harness.deadline) { try await $0.press(.closed) }
        }
        #expect(harness.tree.model.presses.isEmpty)
        #expect(harness.tree.model.selects.isEmpty)
        #expect(harness.host.facts.launches.isEmpty)
        #expect(!harness.ownerRecordExists)
    }

    @Test("A chosen path that is not Device Hub is rejected and nothing is started")
    func invalid() async throws {
        let harness = try harness(running: [])
        let chosen = harness.controller.choosing(application: Copies.other)
        await #expect(throws: DeviceHubError.self) {
            _ = try await chosen.withPoseControls(for: Example.target, deadline: harness.deadline) { try await $0.press(.closed) }
        }
        #expect(harness.host.facts.launches.isEmpty)
        #expect(harness.tree.model.presses.isEmpty)
    }

    @Test("Choosing nil goes back to the automatic pick")
    func clearChoice() async throws {
        let harness = try harness(running: [])
        let automatic = harness.controller.choosing(application: Copies.beta).choosing(application: nil)
        #expect(await automatic.availability() == .launchable(DeviceHubApp(path: Copies.xcode, version: "27.3")))
    }
}

@Suite("Simulator posture setter with a chosen copy")
struct SimulatorPostureSetterChoiceTests {
    @Test("A per-call copy is passed to Device Hub; without one, the setter's own is kept")
    func perCall() async throws {
        let harness = SetterHarness(.opened)
        _ = try await harness.setter.setPosture(.closed, of: Example.fold.udid, deviceHubApplication: ExampleCopies.beta)
        #expect(harness.hub.script.chosen == [ExampleCopies.beta])
        _ = try await harness.set(.opened)
        #expect(harness.hub.script.chosen == [ExampleCopies.beta])
        #expect(harness.device.current.hinge == .opened)
    }

    @Test("Several copies fail with the candidates listed")
    func candidates() async throws {
        let apps = [DeviceHubApp(path: ExampleCopies.beta), DeviceHubApp(path: ExampleCopies.xcode, processIdentifier: 42)]
        let harness = SetterHarness(.opened, script: .init(availability: .multipleCopies(apps)))
        let failure = try await harness.failure(.closed)
        #expect(failure.kind.rawValue == "device_hub_multiple_copies")
        #expect(failure.deviceHubCandidates == apps)
        #expect(!failure.acted)
    }

    @Test("Other failures list no candidates")
    func noCandidates() async throws {
        let harness = SetterHarness(.opened, script: .init(availability: .noDesktopSession))
        #expect(try await harness.failure(.closed).deviceHubCandidates.isEmpty)
    }
}
