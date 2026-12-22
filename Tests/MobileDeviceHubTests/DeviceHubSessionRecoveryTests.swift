import Foundation
import MobileCore
import Synchronization
import TestCommons
import Testing

@testable import MobileDeviceHub

extension ControllerHarness {
    var ownerRecord: DeviceHubOwnerRecord? {
        DeviceHubLock.readOwner(at: scratch.url.appending(path: DeviceHubLock.ownerFileName))
    }

    func writeOwner(_ record: DeviceHubOwnerRecord) throws {
        try JSONEncoder.ownerRecord.encode(record).write(to: scratch.url.appending(path: DeviceHubLock.ownerFileName))
    }

    /// Runs a session expected to fail with a ``DeviceHubError``, and returns it with the report.
    func failingSession(
        target: DeviceHubTarget = Example.target, timeout: TimeInterval = 90,
        _ body: @Sendable (any DeviceHubPoseControls) async throws -> DeviceHubPressReport = { try await $0.press(.closed) }
    ) async throws -> (error: DeviceHubError, report: DeviceHubSessionReport?) {
        let ended = SessionReportBox()
        do {
            _ = try await controller.withPoseControls(
                for: target, deadline: clock.now.addingTimeInterval(timeout), sessionEnded: { ended.set($0) }, body)
        } catch let error as DeviceHubError {
            return (error, ended.report)
        }
        Issue.record("The session did not fail")
        throw ExampleError()
    }
}

@Suite("Device Hub time budget")
struct DeviceHubBudgetTests {
    @Test("Device Hub busy for longer than any one step is waited for within the overall budget")
    func busyFirstUse() async throws {
        var model = Example.model()
        model.hangAfterSelect = 80
        let harness = try ControllerHarness(model)
        let (press, report) = try await harness.press(.closed)
        #expect(press.confirmedByAccessibility)
        #expect(report.accessibilityRetries > 0)
        #expect(report.selectionRestored == true)
    }

    @Test("A device that takes most of a minute to load while Device Hub answers is waited for")
    func slowLoad() async throws {
        var model = Example.model()
        model.loadingAfterSelect = 50
        let harness = try ControllerHarness(model)
        _ = try await harness.press(.closed)
        #expect(harness.tree.model.presses.map(\.udid) == [Example.fold.udid])
    }

    @Test("A sidebar rebuilt while the device is selected is read again")
    func sidebarRebuilt() async throws {
        var model = Example.model()
        model.selectFailures = [.invalidElement]
        let harness = try ControllerHarness(model)
        let (_, report) = try await harness.press(.closed)
        #expect(report.selectionRestored == true)
        #expect(harness.tree.model.presses.map(\.udid) == [Example.fold.udid])
    }

    @Test("Device Hub answering without ever showing the device gives up before the deadline and says so")
    func neverLoads() async throws {
        var model = Example.model()
        model.loadingAfterSelect = 10_000
        let harness = try ControllerHarness(model)
        let started = harness.clock.now
        let (error, _) = try await harness.failingSession(timeout: 300)
        #expect(error.kind == .deviceNotShown)
        #expect(harness.clock.now.timeIntervalSince(started) < 90)
    }

    @Test("The overall deadline cutting a step short is a timeout, not a device that is not shown")
    func deadlineCutsStep() async throws {
        var model = Example.model()
        model.loadingAfterSelect = 50
        let harness = try ControllerHarness(model)
        let (error, report) = try await harness.failingSession(timeout: 5)
        #expect(error == .timedOut(phase: "show_device", accessibilityTimeouts: 0))
        #expect(report?.selectionChanged == true)

        var facts = FakeDeviceHubHost.Facts()
        facts.running = []
        facts.launchStarts = false
        let launching = try ControllerHarness(host: facts)
        let (launchError, launchReport) = try await launching.failingSession(timeout: 5)
        #expect(launchError == .timedOut(phase: "launch", accessibilityTimeouts: 0))
        #expect(launchReport == nil)
    }

    @Test("Nothing is pressed once the budget has run out")
    func noPressWithoutBudget() async throws {
        let harness = try ControllerHarness()
        let clock = harness.clock
        let flag = ActedFlag()
        let (error, report) = try await harness.failingSession(timeout: 30) { controls in
            clock.advance(by: 40)
            return try await controls.press(.closed, onSent: { flag.set() })
        }
        #expect(error == .timedOut(phase: "press", accessibilityTimeouts: 0))
        #expect(!flag.value)
        #expect(report?.pressAttempts == 0)
        #expect(harness.tree.model.presses.isEmpty)
    }

    @Test("A deadline already passed is a timeout, touches nothing, and keeps an earlier holder's record")
    func deadlinePassed() async throws {
        let harness = try ControllerHarness()
        let record = DeviceHubOwnerRecord(
            pid: 99, startedAt: harness.clock.now, device: Example.fold.udid, window: "main", previousSelection: Example.phone.udid)
        try harness.writeOwner(record)
        let (error, report) = try await harness.failingSession(timeout: 0)
        #expect(error == .timedOut(phase: "start", accessibilityTimeouts: 0))
        #expect(error.kind == .timeout)
        #expect(report == nil)
        #expect(harness.tree.model.calls == 0)
        #expect(harness.ownerRecord == record)
    }
}

@Suite("Device Hub press and restore reporting")
struct DeviceHubReportingTests {
    @Test("A press is reported as sent only once it reaches the button")
    func sent() async throws {
        let guarded = try ControllerHarness()
        let tree = guarded.tree
        let guardedFlag = ActedFlag()
        let (error, report) = try await guarded.failingSession { controls in
            tree.update { $0.titleOverride = FakeDeviceHubTree.title(Example.fold2.name) }
            return try await controls.press(.closed, onSent: { guardedFlag.set() })
        }
        #expect(error == .selectionChanged)
        #expect(!guardedFlag.value)
        #expect(report?.pressAttempts == 0)

        for failure in [AXFailure.cannotComplete, .other(-25_200)] {
            var model = Example.model()
            model.pressFailures = Array(repeating: failure, count: 4)
            let harness = try ControllerHarness(model)
            let flag = ActedFlag()
            _ = try? await harness.controller.withPoseControls(for: Example.target, deadline: harness.deadline) {
                try await $0.press(.closed, onSent: { flag.set() })
            }
            #expect(flag.value)
        }

        var revoked = Example.model()
        revoked.pressFailures = [.apiDisabled]
        let harness = try ControllerHarness(revoked)
        let flag = ActedFlag()
        _ = try await harness.failingSession { try await $0.press(.closed, onSent: { flag.set() }) }
        #expect(!flag.value)
    }

    @Test("A failed session reports that the selection was put back")
    func failureReport() async throws {
        var model = Example.model()
        model.pressFailures = [.other(-25_200)]
        let harness = try ControllerHarness(model)
        let (_, report) = try await harness.failingSession()
        #expect(report?.window == .main)
        #expect(report?.selectionChanged == true)
        #expect(report?.selectionRestored == true)
        #expect(report?.pressAttempts == 1)
        #expect(!harness.ownerRecordExists)
    }

    @Test("A selection that could not be put back is reported, and the next session puts it back first")
    func restoreFailsThenRepaired() async throws {
        let harness = try ControllerHarness()
        let tree = harness.tree
        let (_, report) = try await harness.failingSession { _ in
            tree.update { $0.ignoresSelect = true }
            throw DeviceHubError.controlsMissing(found: 0)
        }
        #expect(report?.selectionChanged == true)
        #expect(report?.selectionRestored == false)
        #expect(report?.selectionRestoreFailed == true)
        #expect(tree.model.selected == Example.fold.udid)
        #expect(harness.ownerRecord?.device == Example.fold.udid)
        #expect(harness.ownerRecord?.previousSelection == Example.phone.udid)

        tree.update { $0.ignoresSelect = false }
        let (_, next) = try await harness.press(.closed)
        #expect(next.leftoverSelectionRestored)
        #expect(tree.model.selected == Example.phone.udid)
        #expect(!harness.ownerRecordExists)
    }

    @Test("A successful session whose restore fails keeps the record too")
    func restoreFailsAfterSuccess() async throws {
        let harness = try ControllerHarness()
        let tree = harness.tree
        let result = try await harness.controller.withPoseControls(for: Example.target, deadline: harness.deadline) { controls in
            let press = try await controls.press(.closed)
            tree.update { $0.ignoresSelect = true }
            return press
        }
        #expect(result.report.selectionRestored == false)
        #expect(harness.ownerRecord?.previousSelection == Example.phone.udid)
    }

    @Test("A repair that fails again still remembers the first selection")
    func repairFailsAgain() async throws {
        let harness = try ControllerHarness(Example.model(selected: Example.fold.udid))
        try harness.writeOwner(
            DeviceHubOwnerRecord(
                pid: 99, startedAt: harness.clock.now, device: Example.fold.udid, window: "main", previousSelection: Example.phone.udid))
        harness.tree.update { $0.ignoresSelect = true }
        let (_, report) = try await harness.press(.closed)
        #expect(!report.leftoverSelectionRestored)
        #expect(report.selectionRestored == false)
        #expect(harness.ownerRecord?.device == Example.fold.udid)
        #expect(harness.ownerRecord?.previousSelection == Example.phone.udid)
    }

    @Test("A leftover not put back yet stays in the owner record while the next session works")
    func pendingLeftoverIsCarried() async throws {
        var model = Example.model(selected: Example.fold2.udid)
        model.mainWindowOpen = false
        model.compact = [Example.fold.udid]
        let harness = try ControllerHarness(model)
        try harness.writeOwner(
            DeviceHubOwnerRecord(
                pid: 99, startedAt: harness.clock.now, device: Example.fold2.udid, window: "main", previousSelection: Example.phone.udid))
        let directory = harness.scratch.url
        let during = try await harness.controller.withPoseControls(for: Example.target, deadline: harness.deadline) { _ in
            DeviceHubLock.readOwner(at: directory.appending(path: DeviceHubLock.ownerFileName))
        }.value
        for record in [during, harness.ownerRecord] {
            #expect(record?.device == Example.fold2.udid)
            #expect(record?.previousSelection == Example.phone.udid)
        }
        #expect(during?.pid != 99)
    }

    @Test("A leftover is still put back when selecting the target never lands")
    func leftoverSurvivesFailedSelection() async throws {
        var model = Example.model(selected: Example.fold2.udid)
        // One failure for the repair, one for selecting the target.
        model.selectFailures = [.other(-25_200), .other(-25_200)]
        let harness = try ControllerHarness(model)
        try harness.writeOwner(
            DeviceHubOwnerRecord(
                pid: 99, startedAt: harness.clock.now, device: Example.fold2.udid, window: "main", previousSelection: Example.phone.udid))
        let (_, report) = try await harness.failingSession()
        #expect(report?.selectionRestored == true)
        #expect(harness.tree.model.selected == Example.phone.udid)
    }

    @Test("Nothing to put back, or a person's own choice, leaves no record")
    func noRecordWhenNothingToRepair() async throws {
        let unselected = try ControllerHarness(Example.model(selected: nil))
        let (_, report) = try await unselected.press(.closed)
        #expect(report.selectionRestored == false)
        #expect(!report.selectionRestoreFailed)
        #expect(!unselected.ownerRecordExists)

        let harness = try ControllerHarness()
        let tree = harness.tree
        let (_, changed) = try await harness.failingSession { _ in
            tree.update { $0.selected = Example.fold2.udid }
            throw DeviceHubError.controlsMissing(found: 0)
        }
        #expect(changed?.selectionRestored == false)
        #expect(changed?.selectionRestoreFailed == false)
        #expect(tree.model.selected == Example.fold2.udid)
        #expect(!harness.ownerRecordExists)
    }

    @Test("A selection that was not acknowledged but landed is put back")
    func unacknowledgedSelection() async throws {
        var model = Example.model()
        model.selectUnacknowledged = true
        model.hangAfterSelect = 4
        let harness = try ControllerHarness(model)
        let (error, report) = try await harness.failingSession(timeout: 3)
        #expect(error.kind == .timeout)
        #expect(report?.selectionChanged == true)
        #expect(harness.tree.model.selected == Example.phone.udid)
    }
}

@Suite("Device Hub with its main window closed")
struct DeviceHubClosedWindowTests {
    private func closedWindow(_ change: (inout FakeDeviceHubTree.Model) -> Void = { _ in }) throws -> ControllerHarness {
        var model = Example.model()
        model.mainWindowOpen = false
        change(&model)
        return try ControllerHarness(model)
    }

    @Test("The window is opened from the menu once, and the session goes on")
    func reopens() async throws {
        let harness = try closedWindow()
        let (_, report) = try await harness.press(.closed)
        #expect(report.windowReopened)
        #expect(!report.launched)
        #expect(report.selectionRestored == true)
        #expect(harness.tree.model.menuPresses == ["New Window"])
        #expect(harness.host.facts.launches.isEmpty)
        #expect(harness.tree.model.presses.map(\.udid) == [Example.fold.udid])
    }

    @Test("A Device Hub still starting gets time to show its own window")
    func stillStarting() async throws {
        let harness = try closedWindow()
        let opensAt = harness.clock.now.addingTimeInterval(5)
        harness.tree.update { $0.mainWindowOpensAt = opensAt }
        let (_, report) = try await harness.press(.closed)
        #expect(!report.windowReopened)
        #expect(harness.tree.model.menuPresses.isEmpty)
        #expect(harness.tree.model.presses.map(\.udid) == [Example.fold.udid])
    }

    @Test("A running Device Hub gets time to list a new simulator")
    func rowAppearsLate() async throws {
        var model = Example.model()
        model.hiddenRows = [Example.fold.udid]
        let harness = try ControllerHarness(model)
        let appearsAt = harness.clock.now.addingTimeInterval(5)
        harness.tree.update { $0.rowsAppearAt = appearsAt }
        _ = try await harness.press(.closed)
        #expect(harness.tree.model.presses.map(\.udid) == [Example.fold.udid])
    }

    @Test("An unacknowledged menu press is not repeated")
    func unacknowledged() async throws {
        let harness = try closedWindow { $0.newWindowFailures = [.cannotComplete] }
        let (_, report) = try await harness.press(.closed)
        #expect(report.windowReopened)
        #expect(harness.tree.model.menuPresses == ["New Window"])
    }

    @Test("A window that does not open, or a menu without the item, is deviceNotShown")
    func fallsBack() async throws {
        let stuck = try closedWindow { $0.newWindowOpens = false }
        let (error, _) = try await stuck.failingSession()
        #expect(error.kind == .deviceNotShown)
        #expect(stuck.tree.model.menuPresses == ["New Window"])

        let unknown = try closedWindow { $0.fileMenu = ["New Simulator", "Close"] }
        #expect(try await unknown.failingSession().error.kind == .deviceNotShown)
        #expect(unknown.tree.model.menuPresses.isEmpty)

        let refused = try closedWindow {
            $0.newWindowOpens = false
            $0.newWindowFailures = [.other(-25_200)]
        }
        #expect(try await refused.failingSession().error.kind == .deviceNotShown)
    }

    @Test("A compact window showing the device is used without opening the main window")
    func compactIsEnough() async throws {
        let harness = try closedWindow { $0.compact = [Example.fold.udid] }
        let (_, report) = try await harness.press(.closed)
        #expect(!report.windowReopened)
        #expect(harness.tree.model.menuPresses.isEmpty)
    }

    @Test("A main window open with its sidebar hidden is not joined by a second one")
    func sidebarHidden() async throws {
        var model = Example.model()
        model.sidebarHidden = true
        let harness = try ControllerHarness(model)
        #expect(try await harness.failingSession().error.kind == .deviceNotShown)
        #expect(harness.tree.model.menuPresses.isEmpty)
    }

    @Test("A leftover selection seen only once the window is open is put back after the session")
    func pendingLeftover() async throws {
        let harness = try closedWindow { $0.selected = Example.fold.udid }
        try harness.writeOwner(
            DeviceHubOwnerRecord(
                pid: 99, startedAt: harness.clock.now, device: Example.fold.udid, window: "main", previousSelection: Example.phone.udid))
        let (_, report) = try await harness.press(.closed)
        #expect(report.selectionRestored == true)
        #expect(harness.tree.model.selected == Example.phone.udid)
        #expect(!harness.ownerRecordExists)
    }
}
