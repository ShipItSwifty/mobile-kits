import Foundation
import MobileCore
import TestCommons
import Testing

@testable import MobileDeviceHub

@Suite("Device Hub host lock")
struct DeviceHubLockTests {
    @Test("Acquire, write the owner record, release, and the record is gone")
    func acquireAndRelease() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let directory = scratch.url.appending(path: "hub")
        let clock = SteppedClock()
        let lock = try await DeviceHubLock.acquire(directory: directory, wait: .seconds(1), clock: clock.clock)
        #expect(lock.leftover == nil)
        #expect(lock.waitedSeconds == 0)
        let record = DeviceHubOwnerRecord(pid: 123, startedAt: clock.now, device: "U", window: "main", previousSelection: "P")
        try lock.writeOwner(record)
        #expect(DeviceHubLock.readOwner(at: lock.ownerURL) == record)
        let text = try String(contentsOf: lock.ownerURL, encoding: .utf8)
        #expect(text.contains("\"previous_selection\":\"P\""))
        #expect(text.contains("\"started_at\""))
        lock.release()
        #expect(!FileManager.default.fileExists(atPath: lock.ownerURL.path))
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: DeviceHubLock.lockFileName).path))
        lock.release()
    }

    @Test("A second acquirer waits and gets the lock once it is released")
    func waits() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let clock = SteppedClock()
        let first = try await DeviceHubLock.acquire(directory: scratch.url, wait: .zero, clock: clock.clock)
        let releasing = AutomationClock(
            now: clock.clock.now,
            sleep: { duration in
                try await clock.clock.sleep(duration)
                if clock.sleeps.count == 3 { first.release() }
            },
            timeZone: .current)
        let second = try await DeviceHubLock.acquire(directory: scratch.url, wait: .seconds(5), clock: releasing)
        #expect(second.waitedSeconds > 0)
        #expect(clock.sleeps.count == 3)
        second.release()
    }

    @Test("A holder that keeps the lock past the wait makes the next one busy, naming its pid")
    func busy() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let clock = SteppedClock()
        let holder = try await DeviceHubLock.acquire(directory: scratch.url, wait: .zero, clock: clock.clock)
        try holder.writeOwner(DeviceHubOwnerRecord(pid: 4242, startedAt: clock.now, device: "U"))
        do {
            _ = try await DeviceHubLock.acquire(directory: scratch.url, wait: .seconds(1), clock: clock.clock)
            Issue.record("The lock was taken while held")
        } catch DeviceHubError.busy(let pid, let waited) {
            #expect(pid == 4242)
            #expect(waited >= 1)
            #expect(DeviceHubError.busy(ownerPID: pid, waitedSeconds: waited).kind == .busy)
        }
        holder.release()
    }

    @Test("A record left beside a free lock is reported as leftover")
    func leftover() async throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let clock = SteppedClock()
        let record = DeviceHubOwnerRecord(pid: 99, startedAt: clock.now, device: "U", window: "main", previousSelection: "P")
        do {
            let killed = try await DeviceHubLock.acquire(directory: scratch.url, wait: .zero, clock: clock.clock)
            try killed.writeOwner(record)
            try FileManager.default.copyItem(at: killed.ownerURL, to: scratch.url.appending(path: "kept.json"))
            killed.release()
        }
        try FileManager.default.moveItem(
            at: scratch.url.appending(path: "kept.json"), to: scratch.url.appending(path: DeviceHubLock.ownerFileName))
        let next = try await DeviceHubLock.acquire(directory: scratch.url, wait: .zero, clock: clock.clock)
        #expect(next.leftover == record)
        next.release()
    }
}
