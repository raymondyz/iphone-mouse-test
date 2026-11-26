# Phone Mouse

Turns an iPhone into an optical mouse. The phone's camera watches the desk and works out how far the phone moved between frames. The phone then pairs with the computer as an ordinary Bluetooth mouse, so nothing needs to be installed on the computer. Touch zones on the screen are the buttons and the scroll wheel.

This is the rough prototype from [docs/phone-mouse-prototype-plan.md](docs/phone-mouse-prototype-plan.md), meant to be judged by feel. Measured testing comes later: see [docs/phone-mouse-test-plan.md](docs/phone-mouse-test-plan.md). How the phone can pose as a Bluetooth mouse at all is in [docs/iphone-bluetooth-hid-findings.md](docs/iphone-bluetooth-hid-findings.md).

| Path | What it is |
| --- | --- |
| [ios/](ios/) | iPhone app (Xcode project): camera tracking, touch buttons, and the Bluetooth mouse |
| [mac/](mac/) | Optional Wi-Fi receiver (Swift package), kept as a fallback and for debugging |
| [docs/](docs/) | Prototype plan, test plan, and the Bluetooth findings |

## Run the iPhone app

1. Open `ios/PhoneMouse.xcodeproj` in Xcode.
2. Select the PhoneMouse target, open Signing & Capabilities, and pick your team. If Xcode says the bundle ID `com.raymond.PhoneMouse` is taken, change it to anything unique.
3. Plug in the iPhone, pick it as the run destination, and press Run. The phone needs Developer Mode on (Settings › Privacy & Security).
4. Allow Bluetooth and camera access when asked.

Debug builds compile Swift with `-O`, because the tracker runs on every frame and is much slower unoptimized.

## Connect it to the computer

Keep the app open on the phone. How you connect depends on whether the computer is a Mac signed in to the same Apple ID as the phone.

**Mac on the same Apple ID.** The two are already paired through iCloud, so the Mac never lists Phone Mouse in its Bluetooth settings. Connect from the phone instead:

1. On the phone, open Settings (the gear), then under **Mac on the same Apple ID** tap **Find Mac**.
2. Tap your Mac in the list. The nearest devices are at the top; if your Mac shows no name, pick the strongest "Unnamed Apple device".
3. The readout goes from `Linked to …` to `Connected over Bluetooth`. Slide the phone, and the cursor moves.

The phone remembers that Mac and reconnects to it every time the app opens.

**Any other computer** (a Mac on another Apple ID, Windows, Linux, iPad):

1. Open the computer's Bluetooth settings. **Phone Mouse** appears in the list of nearby devices; connect to it.
2. Accept the pairing request on the phone.
3. The readout should say `Connected over Bluetooth`.

Pairing is needed once; after that the computer reconnects whenever the app is open. The phone is only a mouse while the app is in the foreground, because the camera needs that anyway.

To check from a Mac whether the phone is advertising at all, run `swift mac/tools/ble_scan.swift`. The phone shows up as `Phone Mouse` with service `1812`.

Over Bluetooth, the Mac treats the phone like any mouse. Its own acceleration and System Settings › Mouse › Tracking speed apply, so the app's Acceleration setting is ignored. Set the app's Gain and the Mac's Tracking speed by feel.

**If it won't pair or keeps disconnecting:** forget the pairing on both sides. On the Mac, remove it in System Settings › Bluetooth. On the phone, find the Mac in Settings › Bluetooth, tap ⓘ, then Forget This Device. Then pair again. A stale pairing on either side causes disconnects that only this fixes.

## Wi-Fi fallback: the Mac receiver

If Bluetooth doesn't work on a computer, switch the phone to **Wi-Fi receiver** in Settings › Connection and run the receiver on the Mac:

```sh
cd mac
swift run -c release
```

On first run, macOS asks for Accessibility access for the app you ran it from: Terminal, iTerm or VS Code. Turn it on in System Settings › Privacy & Security › Accessibility, then quit and restart the receiver. Without it, macOS silently ignores the cursor events.

The receiver prints the Mac's IP addresses; enter one in the phone's settings. It listens on UDP port 9876; use `swift run -c release phone-mouse-receiver --port 9000` to change that. To check the receiver without the phone, run `python3 mac/tools/fake_phone.py` in a second terminal, and the cursor should trace two circles.

If the network blocks traffic between devices, as campus Wi-Fi often does, turn on Personal Hotspot and plug the phone into the Mac. The receiver then lists an address on the phone's network (usually `172.20.10.x`); use that one.

The Wi-Fi link is also useful for telling problems apart: if the cursor feels wrong over Bluetooth but fine over Wi-Fi, the Bluetooth link is to blame, not the tracking.

## Using it

Hold the phone face up with its top pointing away from you.

- **Top left / top right:** left and right buttons, covering the top half of the screen by default. Holding a zone and moving drags. After a press, the cursor holds still until the phone clearly moves, and after a click it keeps holding through the double-click time, so the tap's nudge on the phone can't break up a double- or triple-click. Settings › Buttons sets how far (Click hold) and how long (Hold after click). For games or drawing, Move while clicking keeps the cursor moving through clicks instead: no hold, and no freeze after a button touch.
- **Strip between them:** the scroll wheel. Tap it to middle-click, or swipe up and down along it to scroll. The cursor holds still while you scroll, so the swipe's push on the phone doesn't move it.
- **Everything below:** palm rest. Touches there never click, and neither does any contact bigger than a fingertip, anywhere on the screen. It shows a dot that follows the tracked motion, a readout, and what the tracker sees.
- **Touch circles:** green touches click, blue ones scroll, gray ones are ignored as palm, and red ones were too big. Settings › Buttons sets the button area, the largest touch that still counts as a finger, and turns the circles off.
- **Gear:** settings. **Target icon:** recenter the dot. **Down-arrow icon:** reset the height, so the phone counts as on the desk right where it is, for when it's stuck `LIFTED` or the height readout has drifted. It also takes the pre-lift sharpness again, in case the old one came from a sharper spot and kept the phone from landing. Any click does the same whenever the phone isn't tracking (`LIFTED`, `LOST`, `IDLE`, or the motion sensors filling in), and still clicks. All three icons sit at the top of the wheel strip.

The readout, top to bottom:

| Line | Meaning |
| --- | --- |
| State | `TRACKING`, `LOST` (match too weak), `INERTIAL` (motion sensors supplying the motion), `LIFTED`, `FROZEN` (just after a tap, or while scrolling), `HELD` (the click hold: after a press, until the phone clearly moves), or `IDLE` |
| fps · dropped · ms | Camera frame rate, frames the camera dropped, tracker time per frame |
| peak, rest, cutoff | Match strength from 0 to 1, the same with the phone at rest (`–` if it hasn't been at rest lately), and the cutoff below which motion is ignored |
| torch, iso, µs | The torch level, ISO and exposure in use, marked `auto` when Auto light chose them |
| light, sharp | Brightness, and sharpness / how sharp it was just before the last lift. Sharpness counts only fine detail that's still there in the next frame, so sensor noise and the blurred view from up high don't count |
| match | How much of the fine detail repeats from frame to frame / the same just before the last lift. Under 0.3 on the desk, noise swamps the detail, so landing goes by height alone (`lands by height`) |
| height | Camera height above the desk / lift-off distance, then the motion sensors' and the camera's own estimates (`–` when the camera can't measure), in mm |
| lens · heat | Focus lens position, and the phone's thermal state |
| touches, finger | Touches on screen and how many are palm, touches iOS cancelled, and the size of the last click |
| imu | Motion sensor rate, the learned scale in mm per tracker pixel, and how well sensor and camera stroke directions agree (near 1 is good) |
| link | Bluetooth state and reports per second, or the Wi-Fi link |

First things to set, following step 2 of the prototype plan:

1. **Focus:** with the phone on its sled, tap Refocus. If autofocus struggles that close, turn on Manual focus and drag the lens position until the tracker view looks sharpest.
2. **Exposure and ISO:** keep exposure short (start at 500 µs) and raise ISO until the tracker view is clearly visible without blowing out. Once tracking works, turn on Auto light in Settings › Light to save battery and heat: it finds the dimmest torch that still gives a clean image. Set Target brightness to about the `light` value you had when tracking felt good.
3. **Direction:** slide the phone right. If the dot doesn't go right, use Swap axes, Invert X and Invert Y until it follows your hand.
4. **Lift:** set Lens height in Settings › Lift to roughly the lens's distance from the desk. Lift the phone slowly and watch the height line: `cam` should climb by about as much as the phone rises. If quick lifts show `cam` consistently above or below `imu`, adjust Lens height until they agree. Then set Lift-off distance by feel (2 mm to start). If it lands late, lower Landing sharpness. Lift the phone 10 cm or more and check that `sharp` falls well under Landing sharpness × the value after the slash. If `match` on the desk shows `lands by height`, lower Max ISO in Settings › Light (or raise the torch) until it doesn't.
5. **Gain:** set by feel once the cursor moves.
6. **Scroll:** swipe up the wheel on a long page. If it scrolls the wrong way, turn on Invert scroll in Settings › Scroll wheel. Swipe per notch sets the speed, as do the Mac's own Scrolling speed and Natural scrolling settings over Bluetooth.
7. **Rotation:** in Settings › Motion sensors, tap Calibrate rotation. Keep your palm still on the desk, and when asked, twist the phone back and forth around it for 3 seconds. Rotation compensation then turns on, so turning the phone no longer drags the cursor sideways.

Use the phone normally for a minute on a surface the camera tracks, so the motion sensors learn their scale from your strokes. The Learned scale line in settings shows how many strokes it has used.

## How it works

**Tracking.** Each frame, [FrameSampler](ios/PhoneMouse/FrameSampler.swift) shrinks a large square from the middle of the frame to 128 × 128. [PhaseCorrelator](ios/PhoneMouse/PhaseCorrelator.swift) compares it with a keyframe using FFT phase correlation, with Gaussian weighting for accurate subpixel shifts. [MouseEngine](ios/PhoneMouse/MouseEngine.swift) holds a keyframe until the image has moved 8 px, so noise at rest doesn't add up into drift. It also drops motion when the match is weak, the phone looks lifted, or a button was just pressed.

**Motion sensors.** [MotionFusion](ios/PhoneMouse/MotionFusion.swift) reads the accelerometer and gyro at 100 Hz. Settings › Motion sensors picks the source:

- **Camera + motion sensors** (default): when the camera loses track, for example on a flick faster than it can follow or a patch with no texture, the accelerometer takes over from the camera's last speed. The state shows `INERTIAL`.
- **Motion sensors only:** for glass and other surfaces the camera can't see at all.
- **Camera only.**

The accelerometer senses speeding up and slowing down, not position, so its velocity resets to zero every time the phone is still. That keeps the error to a single stroke, but it also means slow, steady motion is invisible to it. It's good for bridging gaps and coarse moves, not fine pointing. Its scale is learned from strokes the camera tracked start to finish. Those strokes also check the sensors' sign: iOS reports acceleration with the opposite sign to the motion, and if strokes keep pointing against the camera, the sign flips. In simulation, a flick the camera lost halfway came out within 5%, and sensor-only 6 cm strokes within 6%. Expect worse on a real desk.

The gyro powers rotation compensation. The camera sits in a corner of the phone, so turning the phone swings it in an arc. After Calibrate rotation, that swing is subtracted using the gyro.

**Lift.** [LiftDetector](ios/PhoneMouse/LiftDetector.swift) works out how high the camera is above the desk two ways, neither affected by room light:

- **Camera:** lifting makes the desk texture look smaller. [ScaleEstimator](ios/PhoneMouse/ScaleEstimator.swift) measures that by resampling each frame's spectrum onto a log-polar grid, where a change of size becomes a simple shift that phase correlation finds (the Fourier-Mellin method). It catches slow lifts, and it isn't fooled by sliding or turning the phone, but it loses track once a lift blurs the image.
- **Motion sensors:** upward acceleration, added up twice. Sure about quick lifts and the bump of setting the phone down, but blind to slow lifts, and it drifts after a second or so in the air.

Near the desk the camera has the final say whenever it can measure, since sliding jiggle doesn't fool it; the motion sensors decide when it can't, as on glass. The phone counts as lifted once the height passes the lift-off distance. It's down again once the height is back under half that and the image is about as sharp as it was just before the lift: the lens is focused for the desk, so being in focus means being back on it. Focus can't tell the desk from a mm or two above it, so it decides alone only when the camera lost track in the air (the heights may have drifted) or once it has held for half a second. In simulation, with sensor noise, quick lifts registered within a frame or two of crossing the distance, and landings came within 20 ms of touchdown. The weak spot is hard sliding jiggle on a surface the camera can't see, which can occasionally look like a lift.

Sharpness comes from [FocusMeter](ios/PhoneMouse/FocusMeter.swift), on a full-resolution patch from the middle of the frame. It can't count on the image going dark in the air: with the torch at full, it did, but under room light with a dim torch (as Auto light leaves it), a camera 30 cm up still sees a bright, blurred view it can track. Counting neighbor differences then fails twice over: sensor noise doesn't blur, and grows with ISO, and the blurred view can have more contrast than the desk. In simulation, that read 0.5 to 1.1 of the desk's sharpness 30 cm up, so the phone counted as down in mid-air. So FocusMeter keeps only a band of fine detail, which leaves out the big blurred shapes, and only the part of it that matches the previous frame where the tracker says the image moved, which leaves out the noise. It weights by energy rather than whitening as phase correlation does, so wood grain, whose detail sits in a narrow band, still scores high. In simulation, 30 cm up it read under 0.4 of the desk's value wherever the desk's `match` was at least 0.3, and the reference before a lift only comes from frames moving slowly enough not to blur.

**Auto light.** The torch is most of the camera's power draw and heat, while exposure and ISO cost nothing. [LightController](ios/PhoneMouse/LightController.swift) keeps the image at the target brightness by lengthening the exposure first (up to Max exposure, past which fast moves blur), then raising the ISO (up to Max ISO), and only then turning the torch up. With light to spare, the torch comes down first, and while the brightness is right it keeps swapping torch for exposure and ISO, so room light takes over when there's enough. Higher ISO is noisier, so it also watches the tracker's match with the phone at rest, when only noise and flicker from room lights can spoil it. If that drops below Min peak at rest, it lowers its ISO ceiling and lets the torch make up the difference. It holds still while the phone is lifted. If the torch is out because the phone is hot, it goes past Max ISO rather than leave the image dark. In simulation, a dark room settled at torch 0.10 instead of 1.0 within about 3 s, and room light switching on or off was handled within about 0.6 s. Its weak spot is room light suddenly switching on, which can leave the image overexposed for about half a second while it turns the torch down before the ISO.

**Bluetooth.** [BluetoothMouse](ios/PhoneMouse/BluetoothMouse.swift) publishes a standard HID-over-GATT mouse, writing every UUID in long 128-bit form to get past iOS's block on the HID service. Its layout follows darwin-bt-remote. Each report is 6 bytes: three buttons, 16-bit X and Y, and a wheel. Motion and scroll notches are added up and sent at most once per report interval (8 ms by default, in Settings › Connection), so reports never queue up and add lag. Button changes go out at once, each in its own report, so a quick tap can't be merged away.

**Wi-Fi.** One 32-byte UDP packet per frame, carrying the button state, the cumulative cursor position and the cumulative scroll count, so a lost packet costs nothing. The receiver turns each scroll notch into one line of scrolling and applies the Mac's Natural scrolling setting itself, since events it posts skip it. It's defined twice, in [ios/PhoneMouse/Packet.swift](ios/PhoneMouse/Packet.swift) and [mac/Sources/PhoneMouseReceiver/Packet.swift](mac/Sources/PhoneMouseReceiver/Packet.swift). Change both together.
