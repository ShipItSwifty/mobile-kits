import Foundation
import MobileCore
import TestCommons
import Testing

@testable import MobileDeviceHub

struct ExampleError: Error, Equatable {}

final class ControllerHarness {
    let tree: FakeDeviceHubTree
    let host: FakeDeviceHubHost
    let clock = SteppedClock()
    let scratch: TemporaryDirectory

    init(_ model: FakeDeviceHubTree.Model = Example.model(), host: FakeDeviceHubHost.Facts = .init()) throws {
        tree = FakeDeviceHubTree(model, clock: clock)
        self.host = FakeDeviceHubHost(host)
        scratch = try TemporaryDirectory()
    }

    deinit { try? scratch.remove() }

    var controller: DeviceHubController {
        DeviceHubController(
            host: host, accessibility: FakeAccessibilityConnector(tree: tree), lockDirectory: scratch.url, clock: clock.clock)
    }

    var deadline: Date { clock.now.addingTimeInterval(90) }

    var ownerRecordExists: Bool {
        FileManager.default.fileExists(atPath: scratch.url.appending(path: DeviceHubLock.ownerFileName).path)
    }

    func press(
        _ pose: DeviceHubPose, target: DeviceHubTarget = Example.target
    ) async throws -> (DeviceHubPressReport, DeviceHubSessionReport) {
        let result = try await controller.withPoseControls(for: target, deadline: deadline) { try await $0.press(pose) }
        return (result.value, result.report)
    }
}

@Suite("Device Hub controller")
struct DeviceHubControllerTests {
    @Test("The target is selected, pressed, and the earlier selection put back")
    func selectPressRestore() async throws {
        let harness = try ControllerHarness()
        let (press, report) = try await harness.press(.partiallyOpen)
        #expect(press == DeviceHubPressReport(attempts: 1, confirmedByAccessibility: true))
        #expect(harness.tree.model.presses.map(\.udid) == [Example.fold.udid])
        #expect(harness.tree.model.presses.map(\.index) == [1])
        #expect(harness.tree.model.selects == [Example.fold.udid, Example.phone.udid])
        #expect(harness.tree.model.selected == Example.phone.udid)
        #expect(report.window == .main)
        #expect(report.selectionChanged)
        #expect(report.selectionRestored == true)
        #expect(report.pressAttempts == 1)
        #expect(report.launched == false)
        #expect(report.appVersion == "27.3")
        #expect(!harness.ownerRecordExists)
    }

    @Test("The selection is put back when the body throws")
    func restoreOnThrow() async throws {
        let harness = try ControllerHarness()
        await #expect(throws: ExampleError.self) {
            _ = try await harness.controller.withPoseControls(for: Example.target, deadline: harness.deadline) { controls -> Int in
                _ = try await controls.press(.closed)
                throw ExampleError()
            }
        }
        #expect(harness.tree.model.selected == Example.phone.udid)
        #expect(!harness.ownerRecordExists)
    }

    @Test("The selection is put back when the task is cancelled")
    func restoreOnCancel() async throws {
        let harness = try ControllerHarness()
        let controller = harness.controller
        let deadline = harness.deadline
        let task = Task {
            try await controller.withPoseControls(for: Example.target, deadline: deadline) { controls -> Int in
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
                return 0
            }
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(harness.tree.model.selected == Example.phone.udid)
        #expect(harness.tree.model.presses.isEmpty)
    }

    @Test("A selection the person changed meanwhile is left alone")
    func personChangedSelection() async throws {
        let harness = try ControllerHarness()
        let tree = harness.tree
        let result = try await harness.controller.withPoseControls(for: Example.target, deadline: harness.deadline) { controls in
            let report = try await controls.press(.open)
            tree.update { $0.selected = Example.fold2.udid }
            return report
        }
        #expect(result.report.selectionRestored == false)
        #expect(harness.tree.model.selected == Example.fold2.udid)
    }

    @Test("A target already selected changes nothing; a compact window needs no selection")
    func noSelectionChange() async throws {
        let selected = try ControllerHarness(Example.model(selected: Example.fold.udid))
        let (_, report) = try await selected.press(.closed)
        #expect(selected.tree.model.selects.isEmpty)
        #expect(report.selectionChanged == false)
        #expect(report.selectionRestored == nil)

        var model = Example.model()
        model.compact = [Example.fold.udid]
        let compact = try ControllerHarness(model)
        let (_, compactReport) = try await compact.press(.closed)
        #expect(compact.tree.model.selects.isEmpty)
        #expect(compact.tree.model.presses.map(\.udid) == [Example.fold.udid])
        #expect(compactReport.window == .compact)
        #expect(compact.tree.model.selected == Example.phone.udid)
    }

    @Test("A changed selection before a press is selected again once and then pressed")
    func reselectOnce() async throws {
        let harness = try ControllerHarness()
        let tree = harness.tree
        _ = try await harness.controller.withPoseControls(for: Example.target, deadline: harness.deadline) { controls in
            tree.update { $0.selected = Example.fold2.udid }
            return try await controls.press(.closed)
        }
        #expect(harness.tree.model.presses.map(\.udid) == [Example.fold.udid])
        #expect(harness.tree.model.selects == [Example.fold.udid, Example.fold.udid, Example.phone.udid])
    }

    @Test("A selection that changes again is selectionChanged and nothing is pressed")
    func selectionChangedTwice() async throws {
        let harness = try ControllerHarness()
        let tree = harness.tree
        await #expect(throws: DeviceHubError.selectionChanged) {
            _ = try await harness.controller.withPoseControls(for: Example.target, deadline: harness.deadline) { controls in
                tree.update {
                    $0.selected = Example.fold2.udid
                    $0.ignoresSelect = true
                }
                return try await controls.press(.closed)
            }
        }
        #expect(harness.tree.model.presses.isEmpty)
        #expect(harness.tree.model.selected == Example.fold2.udid)
    }

    @Test("Another device's title with the target row selected is never pressed")
    func otherDevicesTitle() async throws {
        let harness = try ControllerHarness()
        let tree = harness.tree
        await #expect(throws: DeviceHubError.selectionChanged) {
            _ = try await harness.controller.withPoseControls(for: Example.target, deadline: harness.deadline) { controls in
                tree.update { $0.titleOverride = FakeDeviceHubTree.title(Example.fold2.name) }
                return try await controls.press(.open)
            }
        }
        #expect(harness.tree.model.presses.isEmpty)
    }

    @Test("A press Device Hub does not acknowledge is retried, then reported unconfirmed")
    func unconfirmedPress() async throws {
        var model = Example.model()
        model.pressFailures = Array(repeating: .cannotComplete, count: 4)
        let harness = try ControllerHarness(model)
        let (press, report) = try await harness.press(.closed)
        #expect(press == DeviceHubPressReport(attempts: 4, confirmedByAccessibility: false))
        #expect(report.pressAttempts == 4)

        var flaky = Example.model()
        flaky.pressFailures = [.cannotComplete, .cannotComplete]
        let second = try ControllerHarness(flaky)
        #expect(try await second.press(.closed).0 == DeviceHubPressReport(attempts: 3, confirmedByAccessibility: true))
    }

    @Test("A press error other than a timeout fails the session")
    func pressError() async throws {
        var model = Example.model()
        model.pressFailures = [.other(-25_200)]
        let harness = try ControllerHarness(model)
        await #expect(throws: DeviceHubError.accessibility(code: -25_200, phase: "press")) { _ = try await harness.press(.closed) }
        #expect(harness.tree.model.selected == Example.phone.udid)
    }

    @Test("Handles that went stale are read again from the window")
    func staleHandles() async throws {
        let harness = try ControllerHarness()
        let tree = harness.tree
        _ = try await harness.controller.withPoseControls(for: Example.target, deadline: harness.deadline) { controls in
            await tree.reset()
            return try await controls.press(.closed)
        }
        #expect(harness.tree.model.presses.map(\.udid) == [Example.fold.udid])
        #expect(harness.tree.model.resets >= 2)
    }

    @Test("A selection left by a killed holder is put back only while it still shows that holder's device")
    func leftoverSelection() async throws {
        let record = DeviceHubOwnerRecord(
            pid: 99, startedAt: Date(), device: Example.fold.udid, window: "main", previousSelection: Example.phone.udid)
        let target2 = DeviceHubTarget(udid: Example.fold2.udid, name: Example.fold2.name)

        let harness = try ControllerHarness(Example.model(selected: Example.fold.udid))
        try JSONEncoder.ownerRecord.encode(record).write(to: harness.scratch.url.appending(path: DeviceHubLock.ownerFileName))
        let (_, report) = try await harness.press(.closed, target: target2)
        #expect(report.leftoverSelectionRestored)
        #expect(harness.tree.model.selects == [Example.phone.udid, Example.fold2.udid, Example.phone.udid])

        let moved = try ControllerHarness(Example.model(selected: Example.fold2.udid))
        try JSONEncoder.ownerRecord.encode(record).write(to: moved.scratch.url.appending(path: DeviceHubLock.ownerFileName))
        let (_, movedReport) = try await moved.press(.closed, target: target2)
        #expect(!movedReport.leftoverSelectionRestored)
        #expect(moved.tree.model.selects.isEmpty)
    }

    @Test("An unavailable Device Hub fails before anything is touched")
    func unavailable() async throws {
        let harness = try ControllerHarness(host: FakeDeviceHubHost.Facts(trusted: false))
        await #expect(throws: DeviceHubError.unavailable(.accessibilityNotGranted(hostApp: "ExampleTerminal"))) {
            _ = try await harness.press(.closed)
        }
        #expect(harness.tree.model.calls == 0)
    }

    @Test("A Device Hub that is not running is started in the background")
    func launches() async throws {
        var facts = FakeDeviceHubHost.Facts()
        facts.running = []
        let harness = try ControllerHarness(host: facts)
        let (_, report) = try await harness.press(.closed)
        #expect(report.launched)
        #expect(harness.host.facts.launches == [facts.installed[0]])
        #expect(!report.leftoverSelectionRestored)

        facts.launchStarts = false
        let stuck = try ControllerHarness(host: facts)
        await #expect(throws: DeviceHubError.launchFailed(path: facts.installed[0], reason: "it was not running 60s later")) {
            _ = try await stuck.press(.closed)
        }
        #expect(stuck.tree.model.calls == 0)
    }

    @Test("A device with no pose buttons is controlsMissing, and the selection is put back")
    func controlsMissing() async throws {
        let harness = try ControllerHarness(Example.model(selected: Example.fold.udid))
        let phone = DeviceHubTarget(udid: Example.phone.udid, name: Example.phone.name)
        await #expect(throws: DeviceHubError.controlsMissing(found: 0)) { _ = try await harness.press(.closed, target: phone) }
        #expect(harness.tree.model.selected == Example.fold.udid)
        #expect(harness.tree.model.presses.isEmpty)
    }

    @Test("A device missing from the sidebar, or no window, is deviceNotShown")
    func notShown() async throws {
        var hidden = Example.model()
        hidden.hiddenRows = [Example.fold.udid]
        let filtered = try ControllerHarness(hidden)
        await #expect(throws: DeviceHubError.self) { _ = try await filtered.press(.closed) }
        #expect(filtered.tree.model.selects.isEmpty)

        var closed = Example.model()
        closed.mainWindowOpen = false
        closed.fileMenu = ["Close"]
        let noWindow = try ControllerHarness(closed)
        do {
            _ = try await noWindow.press(.closed)
            Issue.record("Pressed with no window")
        } catch let error as DeviceHubError {
            #expect(error.kind == .deviceNotShown)
        }
    }

    @Test("Device Hub that never answers times out before any press")
    func neverAnswers() async throws {
        var model = Example.model()
        model.failures = Array(repeating: .cannotComplete, count: 10_000)
        let harness = try ControllerHarness(model)
        do {
            _ = try await harness.press(.closed)
            Issue.record("Pressed while Device Hub did not answer")
        } catch let error as DeviceHubError {
            #expect(error.kind == .timeout)
        }
        #expect(harness.tree.model.presses.isEmpty)
    }
}

extension JSONEncoder {
    static var ownerRecord: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
