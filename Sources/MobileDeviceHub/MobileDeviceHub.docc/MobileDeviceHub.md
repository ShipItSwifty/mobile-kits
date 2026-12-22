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
   background when it is not running, opens its main window in the background when it runs without
   one, shows the device (a compact window already showing it, or its row in the main window's
   sidebar), and checks the title and selection before every press.
4. It reads the hinge back for up to eight seconds, presses once more if the fold did not settle,
   and puts the earlier sidebar selection back, also on failure and cancellation. If that fails,
   the lock's owner record stays and the next session puts the selection back first.
5. After closing, if the display read still names the inner display on two reads a second apart,
   it presses Partially Open then Closed once and reports ``StaleDisplayRecovery``.

A press that cannot be read back is ``SimulatorPostureFailureKind/postureUnknown``, never a
success. Every failure carries ``SimulatorPostureChangeFailure/acted``, which says whether the
device may have moved: it is `false` while no press was sent, also when a check just before the
press failed. Mapping kinds to verdicts or messages is the caller's job.

Both a change and a failure carry the ``DeviceHubSessionReport`` of a session that ran. When its
``DeviceHubSessionReport/selectionRestoreFailed`` is `true`, Device Hub may still show the target
instead of what the person had selected. ``DeviceHubSessionReport/selectionRestored`` is also
`false` when that needs no attention: nothing was selected before, or someone picked another device
meanwhile. A caller driving ``DeviceHubController`` directly gets the report
of a failed session through
``DeviceHubControlling/withPoseControls(for:deadline:sessionEnded:_:)``.

### Time budget

The timeout covers the whole operation except putting the selection back. The default is
``SimulatorPostureSetter/defaultTimeout``, three minutes, because the first fold of a new simulator
can take a minute and a half; later ones take seconds. While it does not answer, a session waits
until the overall deadline. A step gives up earlier only when Device Hub keeps answering without
showing what is expected, and then names what is missing. Running out of the overall budget,
including before a session begins, is `device_hub_timeout`, and nothing is pressed once it has run
out. The stale-display repair is skipped, as ``StaleDisplayRecovery/notAttempted``, when too little
time is left for its two presses.

Device Hub's layout is private to Xcode. Anything this build does not recognize (not exactly three
pose buttons in left-to-right order, a missing sidebar row, a window title that names another
device) ends in a named ``DeviceHubError`` rather than a guess.

### Choosing a Device Hub copy

With one copy, nothing needs choosing. With none running, the copy inside the Xcode that
`xcode-select -p` names is started. Otherwise several running copies, or several installed copies
with none inside the selected Xcode, are not guessed between: the result is
``DeviceHubAvailability/multipleCopies(_:)`` (`device_hub_multiple_copies`), and
``DeviceHubAvailability/candidates``, ``DeviceHubError/candidates`` and
``SimulatorPostureChangeFailure/deviceHubCandidates`` list each copy's path, version and process
id so a person can pick one.

Pass the chosen app bundle's path as `application` to ``DeviceHubController/system(lockDirectory:application:)``,
as `deviceHubApplication` to ``SimulatorPostureSetter/init(shell:lockDirectory:deviceHubApplication:)``,
or for one call to ``SimulatorPostureSetter/setPosture(_:of:timeout:deviceHubApplication:)``. The
chosen copy:

- must be a Device Hub app bundle (bundle identifier `com.apple.dt.Devices`), or the result is
  ``DeviceHubAvailability/chosenCopyInvalid(path:reason:)``, reported as `device_hub_invalid_copy`,
  and nothing runs. That is a problem with the path, separate from `device_hub_not_running`: its
  ``DeviceHubInvalidCopyReason`` says whether nothing is at the path, the path is not a readable
  app bundle, or the bundle has another identifier, and
  ``SimulatorPostureChangeFailure/deviceHubInvalidCopyReason`` carries it to the caller;
- is used when it is running, even beside other copies, because a session talks to that one
  process only;
- is started in the background when no copy runs;
- is never started next to another running copy. That is
  ``DeviceHubAvailability/chosenCopyNotRunning(chosen:running:)``, reported as
  `device_hub_multiple_copies` with both copies as candidates, so the person can quit the other one
  or choose it instead. Device Hub is never quit for them.

### What a person at the Mac sees

Device Hub's selected device changes for a few seconds and is put back. The pointer, the keyboard
focus, and the front app do not change, and no existing window is raised, resized, or closed. When
Device Hub runs with its main window closed, and none appears within a few seconds, a new one is opened with its File > New Window menu
item, behind the front app's window, and stays open;
``DeviceHubSessionReport/windowReopened`` reports it. The menu item is recognized by its English
title. If it is not found, or no window appears, the result is `device_hub_device_not_shown`. When the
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
- ``DeviceHubInvalidCopyReason``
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
