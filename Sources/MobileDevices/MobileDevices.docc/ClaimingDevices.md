# Claiming devices

Use ``DeviceClaimStore`` when multiple processes may drive the same simulator, emulator, or
physical device. The store uses a per-device lock so concurrent acquisitions cannot both succeed.

```swift
let claims = DeviceClaimStore(directory: DeviceClaimStore.sharedDirectory())
let claim = try claims.acquire(platform: .android, deviceID: serial, owner: "test-run")
defer { claims.release(claim) }
```

Use the same directory in every cooperating process. `sharedDirectory()` honors
`AMOO_LEASE_DIR`; otherwise it returns `~/.amoo/leases`. Claims expire after the configured TTL.
Call ``DeviceClaimStore/renew(_:now:)`` during long-running work, including while holding the
session lock. Acquisition and explicit reaping check for expired claims under the session lock.
Reading a claim has no side effects.

The claim is cooperative: callers must check access before operating on a device and release or
renew the claim as appropriate. For the shared JSON and lock-file contract, see
<doc:DeviceClaimFormat>.

A tool that does not take claims can still be driving a simulator.
``SimulatorManager/xcodebuildTestRuns(udid:)`` reports the `xcodebuild` test runs that name one by
`id=`, so a caller can refuse the device before claiming it.

## Topics

- ``DeviceClaimStore``
- ``DeviceSessionLock``
- ``ClaimAccess``
- <doc:DeviceClaimFormat>
