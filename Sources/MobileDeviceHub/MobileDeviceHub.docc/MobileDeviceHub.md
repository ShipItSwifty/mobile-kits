# ``MobileDeviceHub``

Fold a foldable iOS simulator through Device Hub, and verify the fold from the simulator itself.

## Overview

Device Hub (`com.apple.dt.Devices`) is Xcode's device window. It has no command-line interface, so
its Closed, Partially Open, and Open buttons are pressed through macOS Accessibility, which macOS
grants per app: the process needs a desktop session and Accessibility granted to the app it runs in
(a terminal, an editor, or an agent's host app). Nothing here ever prompts for it.

``SimulatorPostureSetter`` is the whole operation:

```swift
let change = try await SimulatorPostureSetter().setPosture(.closed, of: udid)
if change.activeDisplayStale == true {
    // Closed, but iOS still reports its inner display; launch the app under test next.
}
```

1. It reads the posture from SpringBoard's hinge log (`SimulatorPostureReader` in `MobileDevices`).
   A device already in the posture is not touched, even on a Mac without Device Hub.
2. It checks Device Hub can be used (``DeviceHubController/availability()``) and that no other
   booted simulator has the same name, because the window title is what ties the buttons on screen
   to a device.
3. ``DeviceHubController`` takes a host-wide lock (``DeviceHubLock``), starts Device Hub in the
   background when it is not running, shows the device (a compact window already showing it, or
   its row in the main window's sidebar), and checks the title and selection before every press.
4. It reads the hinge back for up to eight seconds, presses once more if the fold did not settle,
   and puts the earlier sidebar selection back, also on failure and cancellation.
5. After closing, if the display read still names the inner display on two reads a second apart,
   it presses Partially Open then Closed once and reports ``StaleDisplayRecovery``.

A press that cannot be read back is ``SimulatorPostureFailureKind/postureUnknown``, never a
success. Every failure carries ``SimulatorPostureChangeFailure/acted``, which says whether the
device may have moved; mapping kinds to verdicts or messages is the caller's job.

Device Hub's layout is private to Xcode. Anything this build does not recognize (not exactly three
pose buttons in left-to-right order, a missing sidebar row, a window title that names another
device) ends in a named ``DeviceHubError`` rather than a guess.

### What a person at the Mac sees

Device Hub's selected device changes for a few seconds and is put back. The pointer, the keyboard
focus, and the front app do not change, and no window is raised, resized, or closed. When the
device is already in the posture, or shown in a compact window, nothing visible changes. Device Hub
is never quit.

## Topics

### Setting a posture

- ``SimulatorPostureSetter``
- ``SimulatorPostureChange``
- ``SimulatorPostureChangeFailure``
- ``SimulatorPostureFailureKind``
- ``StaleDisplayRecovery``

### Driving Device Hub

- ``DeviceHubController``
- ``DeviceHubControlling``
- ``DeviceHubPoseControls``
- ``DeviceHubPose``
- ``DeviceHubTarget``
- ``DeviceHubAvailability``
- ``DeviceHubApp``
- ``DeviceHubSessionReport``
- ``DeviceHubPressReport``
- ``DeviceHubWindowKind``
- ``DeviceHubError``
- ``DeviceHubFailureKind``

### Sharing Device Hub between processes

- ``DeviceHubLock``
- ``DeviceHubOwnerRecord``
- ``SimulatorListing``
