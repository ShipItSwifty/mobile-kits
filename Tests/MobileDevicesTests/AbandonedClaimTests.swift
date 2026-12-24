import Foundation
import MobileCore
import SwiftyShell
import Synchronization
import TestCommons
import Testing

@testable import MobileDevices

/// A process that ran and exited, so its pid belongs to nobody.
func exitedProcessID() throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["true"]
    try process.run()
    process.waitUntilExit()
    return process.processIdentifier
}

@Suite("Abandoned device claims")
struct AbandonedClaimTests {
    @Test("A claim whose holder process is gone does not block the device")
    func deadHolder() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let reaped = Mutex<[String]>([])
        let store = DeviceClaimStore(directory: scratch.url.appending(path: "leases"), ttl: 86_400) { claim in
            reaped.withLock { $0.append(claim.id) }
        }
        let abandoned = try store.acquire(platform: .ios, deviceID: "U", owner: "crashed run", holderPID: try exitedProcessID())
        #expect(store.isAbandoned(abandoned))
        #expect(store.access(deviceID: "U", presenting: nil) == .free)
        #expect(store.access(deviceID: "U", presenting: abandoned.id) == .owned(abandoned))
        #expect(reaped.withLock { $0 }.isEmpty, "Reading must not reap")

        let next = try store.acquire(platform: .ios, deviceID: "U", owner: "next run", holderPID: getpid())
        #expect(store.claim(forDevice: "U") == next)
        #expect(reaped.withLock { $0 } == [abandoned.id])
    }

    @Test("A sweep retires abandoned claims but not one whose device a session is driving")
    func sweep() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let store = DeviceClaimStore(directory: scratch.url.appending(path: "leases"))
        let claim = try store.acquire(platform: .ios, deviceID: "U", holderPID: try exitedProcessID())
        let lock = try DeviceSessionLock(deviceID: "U", store: store)
        #expect(store.reapExpired().isEmpty)
        lock.release()
        #expect(store.reapExpired().map(\.id) == [claim.id])
    }

    @Test("A live holder, one of another user, and no holder all keep the claim")
    func liveHolders() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let store = DeviceClaimStore(directory: scratch.url.appending(path: "leases"))
        for (device, pid) in [("own", getpid()), ("system", 1), ("none", nil), ("invalid", -1)] as [(String, Int32?)] {
            let claim = try store.acquire(platform: .ios, deviceID: device, holderPID: pid)
            #expect(!store.isAbandoned(claim), "\(device)")
            #expect(throws: MobileKitError.self) { try store.acquire(platform: .ios, deviceID: device) }
        }
    }

    @Test("A holder pid that a later process took over counts as gone")
    func reusedPID() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let store = DeviceClaimStore(directory: scratch.url.appending(path: "leases"))
        let claim = try store.acquire(platform: .ios, deviceID: "U", holderPID: getpid())
        // The claim was last written before this process existed, so this process is not the holder.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: store.fileURL(deviceID: "U").path)
        #expect(store.isAbandoned(claim))
    }

    @Test("A renewal racing the reaper waits, then fails, so no surviving claim was reaped")
    func renewalDuringReaping() throws {
        let scratch = try TemporaryDirectory()
        defer { try? scratch.remove() }
        let directory = scratch.url.appending(path: "leases")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let later = start.addingTimeInterval(120)
        let owner = DeviceClaimStore(directory: directory, ttl: 60)
        let original = try owner.acquire(platform: .ios, deviceID: "U", owner: "owner", now: start)

        let renewed = Mutex<Bool?>(nil)
        let finished = DispatchSemaphore(value: 0)
        let taker = DeviceClaimStore(directory: directory, ttl: 60) { _ in
            Thread.detachNewThread {
                let result = (try? owner.renew(original, now: later)) != nil
                renewed.withLock { $0 = result }
                finished.signal()
            }
            // Long enough for a renewal that is not held back to land while the reaper still runs.
            #expect(finished.wait(timeout: .now() + 0.3) == .timedOut)
        }
        let taken = try taker.acquire(platform: .ios, deviceID: "U", owner: "taker", now: later)
        #expect(finished.wait(timeout: .now() + 10) == .success)
        #expect(renewed.withLock { $0 } == false)
        #expect(owner.claim(forDevice: "U", now: later)?.id == taken.id)
    }
}
