# Touchscreen scrolling

Settings → **Touchscreen scrolling** selects how two fingers on the iPad or
iPhone screen reach macOS:

- **Mouse wheel** sends vertical and horizontal wheel steps through a virtual USB
  mouse. It bypasses macOS's interpretation of touchscreen contacts as a Magic
  Trackpad gesture.
- **Mac trackpad** sends all contacts to the existing virtual Magic Trackpad 2,
  including two-finger scrolling, momentum and pinch gestures.

Mouse wheel is the default. Its speed slider ranges from 0.25× to 3×, with a 1×
default. **Reverse two-finger scrolling** reverses both axes. These preferences
are captured at the start of a contact sequence and apply to the next gesture.
Physical mouse and Magic Keyboard settings are separate. The guest's Mouse
natural-scrolling preference can also affect the visible direction.

## Smooth scrolling with Mos

This mode emits ordinary wheel steps; Henge does not interpolate them or add
release momentum. **For the smooth-scrolling setup described here, install Mos
inside the macOS guest.** Basic wheel scrolling works without Mos.

In Terminal **inside the macOS guest**, install and open Mos with Homebrew:

```sh
brew install --cask mos
open -a Mos
```

If Homebrew is not installed in that guest, follow the installation instructions
at [brew.sh](https://brew.sh/) first. Installing it on the physical Mac or iPad
does not install Mos in the guest.

Grant Mos its requested Accessibility permission and enable **Smooth Scrolling**.
If macOS asks for access, open the guest's System Settings → Privacy & Security →
Accessibility and enable Mos there.
Keep Mos's reverse setting off initially if Henge's
direction is already correct, so reversal is not applied twice. Mos is a
separate application and is not included or installed by Henge. See its
[documentation](https://github.com/Caldis/Mos/blob/master/README.enUS.md) for
its current requirements and per-app settings.

Mos smooths the wheel events it receives. It does not turn this path into
pixel-precision input or restore touchscreen pinch gestures; select Mac
trackpad mode for those native gestures.

## Gesture transitions

One finger points through the native trackpad. Adding a second finger releases
that contact before wheel input begins. Lifting one finger stops the wheel;
the remaining finger cannot suddenly move the pointer. A new pair gets a fresh
centroid and discards the old pair's fractional movement.

Adding a third or fourth finger stops wheel input and begins native contacts at
their current positions. The sequence then stays native until all fingers
lift, including its two-finger tail. Four-finger taps still reveal the controls.
Tap-to-click, two-finger right-click, and one-finger hold/drag remain available.
Cancelled gestures cannot generate a tap, right-click or control reveal.

Two-finger taps use the USB mouse's actual secondary button once that device is
ready. The press and release are queued together while preserving any physical
mouse buttons already held. This avoids the legacy Control-plus-left-click
workaround becoming Command-click when the guest remaps Control and Command.
Before USB mouse readiness, the existing Control-click fallback still applies.

Cancellation, removal of the input surface, or app deactivation releases native
contacts and any held touchscreen drag. If the USB mouse is unavailable when a
gesture starts, that gesture uses the trackpad. If the mouse becomes unavailable
during wheel input, the gesture stops until all fingers lift; its movement is
never replayed through a different device.

## Implementation and verification

`TouchScrollWheel` converts the two-finger centroid in UIKit points. It reserves
six points of initial movement for a tap, then emits one wheel unit per 24
additional points at 1×. Independent axis remainders preserve slow, fractional
movement across callbacks. There is no velocity estimate or momentum timer.
Already queued reports still depend on the guest's input processing.

`TouchScrollRouting` produces explicit release/begin/move plans so wheel input
and native two-finger contacts are never sent together. The C bridge holds the
existing VM lifecycle lock; the USB report queue is protected by its controller
mutex and publishes readiness atomically.

The USB mouse occupies xHCI port 3. The existing keyboard, trackpad, physical
input routing and virtio mouse remain. The controller layout change invalidates
older Instant Resume snapshots through the existing snapshot ABI check; start
the Mac normally after updating. Its disk is unchanged.

Run the focused checks on a Mac with Xcode selected:

```sh
make test-touch-scroll test-xhci-mouse
```

The pure Swift suites cover slop, fractional accumulation, callback subdivision,
axes, direction, speed, contact changes, cancellation, exclusive routing and
readiness changes. The C suite checks the real controller's port capability and
USB mouse report queue, including large signed deltas and button releases under saturation. The IPA
workflow runs these checks before building.

With a Linux Swift toolchain, use
`make test-touch-scroll TOUCH_SCROLL_SWIFTC=swiftc`; the C suite also runs on Linux. These checks do not
replace an iPad test of guest scrolling, taps, one-finger lift, three/four-finger
transitions, and app deactivation.

The wheel path was tested in a custom iPad build and reported consistent and
usable at 1.5× with reversal enabled. That establishes the wheel workaround,
not the smoothness of a Mos configuration or every macOS/app combination.

The USB HID mouse device is extracted from Oliver Ames's
[docked-input contribution, PR #191](https://github.com/Leviidev/Henge/pull/191)
(head `09b7aef5b90ca337fddcc28ecdc6b3704753e122`). Only the mouse device and the
scroll/readiness bridge are needed here; the contribution's physical input,
keyboard, audio and UI changes are not included. The extracted device also keeps
the tested atomic-readiness, serialized-reset and full-queue-release fixes.
