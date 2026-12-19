import Foundation
import MobileCore
import Testing

@testable import MobileDeviceHub

enum Example {
    static let fold = FakeDeviceHubTree.Device(udid: "00000000-0000-0000-0000-0000000000A1", name: "Example Fold")
    static let fold2 = FakeDeviceHubTree.Device(udid: "00000000-0000-0000-0000-0000000000A2", name: "Example Fold 2")
    static let phone = FakeDeviceHubTree.Device(udid: "00000000-0000-0000-0000-0000000000B1", name: "Example Phone", foldable: false)
    static let target = DeviceHubTarget(udid: fold.udid, name: fold.name)

    static func model(selected: String? = phone.udid) -> FakeDeviceHubTree.Model {
        FakeDeviceHubTree.Model(devices: [phone, fold, fold2], selected: selected)
    }

    static func button(_ description: String?, _ x: Double?, id: Int) -> DeviceHubPoseButton {
        DeviceHubPoseButton(handle: AXHandle(id: id), description: description, minX: x)
    }
}

@Suite("Device Hub window reader")
struct DeviceHubWindowReaderTests {
    func reader(_ tree: FakeDeviceHubTree, clock: SteppedClock = SteppedClock()) -> DeviceHubWindowReader {
        DeviceHubWindowReader(ax: AccessibilityCaller(tree: tree, clock: clock.clock, retryInterval: .milliseconds(250)) { nil })
    }

    func phase(_ clock: SteppedClock) -> DeviceHubPhase {
        DeviceHubPhase(name: "test", deadline: clock.now.addingTimeInterval(30))
    }

    @Test("Three buttons left to right are valid, labelled in English or not")
    func validLayouts() {
        let english = [Example.button("Closed", 1, id: 1), Example.button("Partially Open", 2, id: 2), Example.button("Open", 3, id: 3)]
        #expect(DeviceHubWindowReader.layout(of: english) == .valid)
        let localized = [Example.button("Fermé", 1, id: 1), Example.button("Entrouvert", 2, id: 2), Example.button("Ouvert", 3, id: 3)]
        #expect(DeviceHubWindowReader.layout(of: localized) == .valid)
    }

    @Test("Wrong counts, order, or English labels are rejected")
    func invalidLayouts() {
        #expect(DeviceHubWindowReader.layout(of: []) == .wrongCount(0))
        let two = [Example.button("Closed", 1, id: 1), Example.button("Open", 2, id: 2)]
        #expect(DeviceHubWindowReader.layout(of: two) == .wrongCount(2))
        let four = (0..<4).map { Example.button(nil, Double($0), id: $0) }
        #expect(DeviceHubWindowReader.layout(of: four) == .wrongCount(4))
        let unordered = [Example.button("Closed", 1, id: 1), Example.button("Partially Open", 3, id: 2), Example.button("Open", 2, id: 3)]
        #expect(DeviceHubWindowReader.layout(of: unordered) == .outOfOrder)
        let noX = [Example.button("Closed", 1, id: 1), Example.button("Partially Open", nil, id: 2), Example.button("Open", 3, id: 3)]
        #expect(DeviceHubWindowReader.layout(of: noX) == .outOfOrder)
        let swapped = [Example.button("Open", 1, id: 1), Example.button("Partially Open", 2, id: 2), Example.button("Closed", 3, id: 3)]
        #expect(DeviceHubWindowReader.layout(of: swapped) == .outOfOrder)
    }

    @Test("A title names a device exactly or before the separator, never by a shared prefix")
    func titles() {
        #expect(DeviceHubWindowReader.titleMatches("Example Fold", name: "Example Fold"))
        #expect(DeviceHubWindowReader.titleMatches("Example Fold \u{2013} iOS 27.3", name: "Example Fold"))
        #expect(!DeviceHubWindowReader.titleMatches("Example Fold 2 \u{2013} iOS 27.3", name: "Example Fold"))
        #expect(!DeviceHubWindowReader.titleMatches("Example Fold 2", name: "Example Fold"))
        #expect(!DeviceHubWindowReader.titleMatches(nil, name: "Example Fold"))
    }

    @Test("The main window gives rows, the selection, and the action bar's three buttons, not the toolbar's")
    func mainWindow() async throws {
        let clock = SteppedClock()
        let tree = FakeDeviceHubTree(Example.model(selected: Example.fold.udid))
        let window = try #require(try await reader(tree, clock: clock).locate(Example.target, phase: phase(clock)))
        #expect(window.kind == .main)
        #expect(window.rows.map(\.udid) == [Example.phone.udid, Example.fold.udid, Example.fold2.udid])
        #expect(window.selectedUDID == Example.fold.udid)
        #expect(window.buttons.map(\.description) == ["Closed", "Partially Open", "Open"])
        #expect(DeviceHubWindowReader.layout(of: window.buttons) == .valid)
    }

    @Test("A compact window showing the device is preferred; one for a same-prefixed device is not")
    func compact() async throws {
        let clock = SteppedClock()
        var model = Example.model()
        model.compact = [Example.fold2.udid]
        let tree = FakeDeviceHubTree(model)
        let other = try #require(try await reader(tree, clock: clock).locate(Example.target, phase: phase(clock)))
        #expect(other.kind == .main)
        tree.update { $0.compact = [Example.fold2.udid, Example.fold.udid] }
        let window = try #require(try await reader(tree, clock: clock).locate(Example.target, phase: phase(clock)))
        #expect(window.kind == .compact)
        #expect(window.rows.isEmpty)
        #expect(window.buttons.count == 3)
    }

    @Test("No window at all is nothing found")
    func noWindow() async throws {
        let clock = SteppedClock()
        var model = Example.model()
        model.mainWindowOpen = false
        #expect(try await reader(FakeDeviceHubTree(model), clock: clock).locate(Example.target, phase: phase(clock)) == nil)
    }
}

@Suite("Device Hub Accessibility retry policy")
struct AccessibilityCallerTests {
    func caller(_ tree: FakeDeviceHubTree, _ clock: SteppedClock) -> AccessibilityCaller {
        AccessibilityCaller(tree: tree, clock: clock.clock, retryInterval: .milliseconds(250)) { "ExampleTerminal" }
    }

    @Test("Calls Device Hub did not answer are retried and counted until one succeeds")
    func retriesUntilSuccess() async throws {
        let clock = SteppedClock()
        var model = Example.model()
        model.failures = [.cannotComplete, .cannotComplete, .cannotComplete]
        let ax = caller(FakeDeviceHubTree(model), clock)
        let windows = try await ax.list(DeviceHubPhase(name: "find", deadline: clock.now.addingTimeInterval(30))) { try await $0.windows() }
        #expect(windows.count == 1)
        #expect(ax.retryCount == 3)
        #expect(clock.sleeps == Array(repeating: .milliseconds(250), count: 3))
    }

    @Test("Retries stop at the phase deadline with a timeout that counts them")
    func timesOut() async throws {
        let clock = SteppedClock()
        var model = Example.model()
        model.failures = Array(repeating: .cannotComplete, count: 100)
        let ax = caller(FakeDeviceHubTree(model), clock)
        await #expect(throws: DeviceHubError.timedOut(phase: "find", accessibilityTimeouts: 4)) {
            _ = try await ax.list(DeviceHubPhase(name: "find", deadline: clock.now.addingTimeInterval(1))) { try await $0.windows() }
        }
    }

    @Test("Revoked permission, vanished elements, and other errors map by kind")
    func mapping() async throws {
        let clock = SteppedClock()
        let phase = DeviceHubPhase(name: "select", deadline: clock.now.addingTimeInterval(30))
        var model = Example.model()
        model.failures = [.apiDisabled]
        let disabled = caller(FakeDeviceHubTree(model), clock)
        await #expect(throws: DeviceHubError.unavailable(.accessibilityNotGranted(hostApp: "ExampleTerminal"))) {
            _ = try await disabled.list(phase) { try await $0.windows() }
        }
        model.failures = [.invalidElement]
        await #expect(throws: StaleElement.self) {
            _ = try await caller(FakeDeviceHubTree(model), clock).list(phase) { try await $0.windows() }
        }
        model.failures = [.other(-25_200)]
        #expect(try await caller(FakeDeviceHubTree(model), clock).read(phase) { try await $0.windows() } == nil)
        model.failures = [.other(-25_200)]
        await #expect(throws: DeviceHubError.accessibility(code: -25_200, phase: "select")) {
            try await caller(FakeDeviceHubTree(model), clock).act(phase) { try await $0.select(AXHandle(id: 1)) }
        }
    }
}

@Suite("Device Hub availability")
struct DeviceHubAvailabilityTests {
    let xcode = "/Applications/Xcode.app/Contents/Applications/DeviceHub.app"
    let beta = "/Applications/Xcode-beta.app/Contents/Applications/DeviceHub.app"

    @Test("Checks run in order: host, desktop session, permission")
    func order() {
        var facts = FakeDeviceHubHost.Facts(isSupported: false, desktopSession: false, trusted: false)
        #expect(DeviceHubAvailability.resolve(host: FakeDeviceHubHost(facts), developerDirectory: nil) == .unsupportedHost)
        facts.isSupported = true
        #expect(DeviceHubAvailability.resolve(host: FakeDeviceHubHost(facts), developerDirectory: nil) == .noDesktopSession)
        facts.desktopSession = true
        #expect(
            DeviceHubAvailability.resolve(host: FakeDeviceHubHost(facts), developerDirectory: nil)
                == .accessibilityNotGranted(hostApp: "ExampleTerminal"))
        #expect(DeviceHubAvailability.accessibilityNotGranted(hostApp: nil).failureKind == .accessibilityNotGranted)
    }

    @Test("One running copy is used; several are listed")
    func running() {
        var facts = FakeDeviceHubHost.Facts()
        facts.running = [DeviceHubApp(path: beta, processIdentifier: 7)]
        #expect(DeviceHubAvailability.resolve(host: FakeDeviceHubHost(facts), developerDirectory: nil) == .running(facts.running[0]))
        facts.running.append(DeviceHubApp(path: xcode, processIdentifier: 8))
        let availability = DeviceHubAvailability.resolve(host: FakeDeviceHubHost(facts), developerDirectory: nil)
        #expect(availability == .multipleCopies(facts.running.sorted { $0.path < $1.path }))
        #expect(availability.candidates.map(\.path) == [beta, xcode].sorted())
        #expect(availability.failureKind == .multipleCopies)
        #expect(!availability.canControl)
    }

    @Test("With none running, the selected Xcode's copy is launched, else the only one, else nothing is guessed")
    func launchable() {
        var facts = FakeDeviceHubHost.Facts()
        facts.running = []
        facts.installed = [beta, xcode]
        let preferred = DeviceHubAvailability.resolve(
            host: FakeDeviceHubHost(facts), developerDirectory: "/Applications/Xcode.app/Contents/Developer")
        #expect(preferred == .launchable(DeviceHubApp(path: xcode, version: "27.3")))
        #expect(preferred.canControl)
        let unselected = DeviceHubAvailability.resolve(
            host: FakeDeviceHubHost(facts), developerDirectory: "/Applications/Other.app/Contents/Developer")
        #expect(unselected == .multipleCopies([beta, xcode].sorted().map { DeviceHubApp(path: $0, version: "27.3") }))
        facts.installed = [beta]
        #expect(
            DeviceHubAvailability.resolve(host: FakeDeviceHubHost(facts), developerDirectory: nil)
                == .launchable(DeviceHubApp(path: beta, version: "27.3")))
        facts.installed = []
        let none = DeviceHubAvailability.resolve(host: FakeDeviceHubHost(facts), developerDirectory: nil)
        #expect(none == .notInstalled)
        #expect(none.failureKind == .notRunning)
    }
}
