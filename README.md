# Phone Mouse

Turns an iPhone into an optical mouse for a Mac. The phone's camera watches the desk, works out how far the phone moved between frames, and sends that to a small receiver on the Mac, which moves the cursor. Touch zones on the screen are the buttons.

This is the rough prototype from [docs/phone-mouse-prototype-plan.md](docs/phone-mouse-prototype-plan.md), meant to be judged by feel. Measured testing comes later: see [docs/phone-mouse-test-plan.md](docs/phone-mouse-test-plan.md).

| Path | What it is |
| --- | --- |
| [ios/](ios/) | iPhone app (Xcode project): camera tracking, touch buttons, sends motion over UDP |
| [mac/](mac/) | Mac receiver (Swift package): receives the packets and posts mouse events |
| [docs/](docs/) | Prototype plan and test plan |

## Run the Mac receiver

```sh
cd mac
swift run -c release
```

On first run, macOS asks for Accessibility access for the app you ran it from: Terminal, iTerm or VS Code. Turn it on in System Settings › Privacy & Security › Accessibility, then quit and restart the receiver. Without it, macOS silently ignores the cursor events.

The receiver prints the Mac's IP addresses. It listens on UDP port 9876; use `swift run -c release phone-mouse-receiver --port 9000` to change that.

To check the receiver without the phone, run `python3 mac/tools/fake_phone.py` in a second terminal. It sends the same packets the phone does, and the cursor should trace two circles.

## Run the iPhone app

1. Open `ios/PhoneMouse.xcodeproj` in Xcode.
2. Select the PhoneMouse target, open Signing & Capabilities, and pick your team. If Xcode says the bundle ID `com.raymond.PhoneMouse` is taken, change it to anything unique.
3. Plug in the iPhone, pick it as the run destination, and press Run. The phone needs Developer Mode on (Settings › Privacy & Security).
4. Allow camera and local network access when asked.
5. Tap the gear (top center) and enter one of the Mac's IP addresses from the receiver.

Debug builds compile Swift with `-O`, because the tracker runs on every frame and is much slower unoptimized.

If the network blocks traffic between devices, as campus Wi-Fi often does, turn on Personal Hotspot and plug the phone into the Mac. The receiver then lists an address on the phone's network (usually `172.20.10.x`); use that one.

## Using it

Hold the phone face up with its top pointing away from you.

- **Top left / top right:** left and right buttons, covering the top half of the screen by default. Holding a zone and moving drags.
- **Everything below:** palm rest. Touches there never click, and neither does any contact bigger than a fingertip, anywhere on the screen. It shows a dot that follows the tracked motion, a readout, and what the tracker sees.
- **Touch circles:** green touches click, gray ones are ignored as palm, and red ones were too big. Settings › Buttons sets the button area, the largest touch that still counts as a finger, and turns the circles off.
- **Gear:** settings. **Target icon:** recenter the dot.

The readout, top to bottom:

| Line | Meaning |
| --- | --- |
| State | `TRACKING`, `LOST` (match too weak), `LIFTED`, `FROZEN` (just after a tap), or `IDLE` |
| fps · dropped · ms | Camera frame rate, frames the camera dropped, tracker time per frame |
| peak / cutoff | Match strength from 0 to 1, and the cutoff below which motion is ignored |
| light, sharp | Current value / on-desk baseline, used to detect lifting |
| lens · heat | Focus lens position, and the phone's thermal state |

First things to set, following step 2 of the prototype plan:

1. **Focus:** with the phone on its sled, tap Refocus. If autofocus struggles that close, turn on Manual focus and drag the lens position until the tracker view looks sharpest.
2. **Exposure and ISO:** keep exposure short (start at 500 µs) and raise ISO until the tracker view is clearly visible without blowing out.
3. **Direction:** slide the phone right. If the dot doesn't go right, use Swap axes, Invert X and Invert Y until it follows your hand.
4. **Lift:** watch light and sharp as you lift the phone, and set the two lift ratios so it switches to `LIFTED` early in the lift. Tap Recalibrate with the phone on the desk if the baseline looks off.
5. **Gain:** set by feel once the cursor moves.

## How the tracking works

Each frame, [FrameSampler](ios/PhoneMouse/FrameSampler.swift) shrinks a large square from the middle of the frame to 128 × 128. [PhaseCorrelator](ios/PhoneMouse/PhaseCorrelator.swift) compares it with a keyframe using FFT phase correlation, with Gaussian weighting for accurate subpixel shifts. [MouseEngine](ios/PhoneMouse/MouseEngine.swift) holds a keyframe until the image has moved 8 px, so noise at rest doesn't add up into drift. It also drops motion when the match is weak, the phone looks lifted, or a button was just pressed.

## Wire format

One 32-byte UDP packet per frame, carrying the button state and the cumulative cursor position, so a lost packet costs nothing. It's defined twice, in [ios/PhoneMouse/Packet.swift](ios/PhoneMouse/Packet.swift) and [mac/Sources/PhoneMouseReceiver/Packet.swift](mac/Sources/PhoneMouseReceiver/Packet.swift). Change both together.
