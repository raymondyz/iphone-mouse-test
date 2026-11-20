# Phone Optical Mouse: Prototype Plan

Nov 14, 2026 · Raymond

## Goal

Get a rough version moving the Mac cursor as fast as possible, and judge it by feel. No motion rig, no recorded-video analysis, no printed sled. If it feels promising, the [test plan](phone-mouse-test-plan.md) takes over to measure and harden it.

The prototype is two small programs:

- **Phone app:** reads the downward camera, works out how far the desk moved between frames, and sends that shift plus button state to the Mac
- **Mac receiver:** a small command-line Swift tool that receives those packets and moves the cursor

Not in the prototype: IMU fusion, rotation compensation, scrolling, Bluetooth, and any measurement. All of that waits until the prototype feels worth it.

## Step 0: Check the camera can see the desk

Ten minutes, no code. Open the Camera app in video mode with the flash on, so the light stays lit. Hold the phone flat a couple of centimetres above your desk and look at the screen. On Pro iPhones, macro switches on by itself this close.

You want visible texture: grain, weave, speckle. Note roughly what height looks sharpest. Try your desk and a mousepad.

If nothing shows texture at any height, try a clip-on macro lens. If that fails too, read the fallbacks at the end of the test plan before writing any code.

**Result (Nov 14):** the camera focuses down to about 1 cm. Closer than that, coarse wood grain is still visible, just blurry.

## Step 1: Temporary sled

Hold the lens about 1.5 cm above the desk, a bit above the 1 cm focus limit. That margin keeps focus from sitting right at its edge, and the view gets wider as the camera rises (1.5 cm sees half again as much as 1 cm), so fast moves stay in frame. Go lower if texture looks faint; go higher if fast moves lose track.

Use whatever is on hand: stacked felt furniture pads (they also glide), LEGO bricks taped to the case corners, or a cut-down box. The camera bump sticks out, so measured from the back of the case, the feet need to be about 1.5 cm plus the bump's height. It only needs to stay put while you slide it and press on the screen.

If room light washes out the image, tape a paper skirt around the edge.

## Step 2: Tracking on the phone alone

Get tracking working with nothing but the phone: a dot on screen that moves as you slide the phone across the desk. No Mac or network yet.

**Camera settings** (just set these, no need to test them):

- The ultra-wide camera if the phone has macro. It has no optical stabilization, and its field of view is about right for speed. Otherwise, the main camera with a clip-on macro lens.
- The physical camera device (`builtInUltraWideCamera`), not the multi-camera device, so it can't switch lenses mid-use.
- The highest frame rate the camera offers, 120 or 240 fps.
- Torch on. Tap to focus once, then lock focus.
- Video stabilization off.
- Custom exposure starting around 1/2000 s, with ISO raised until the image looks bright enough.

**Tracker:** phase correlation between consecutive frames, on the gray (luma) image of a center region downsampled to 128 × 128. Keep that region large, most of the frame's short side, so fast moves stay inside it. The height of the correlation peak doubles as a confidence score. When it drops, output zero motion.

**Lift:** don't rely on confidence alone. Coarse grain stays visible even out of focus, so the tracker may keep following the desk while you lift and reposition. Two cheap checks catch a lift sooner. The image darkens sharply as the torch moves away from the desk: about a third of the brightness at 1 cm up. It also loses sharpness, which you can score as the average difference between neighboring pixels. Compare both with their values while the phone sits on the desk, and stop output when either drops past a threshold.

**On screen:** the dot, plus fps, confidence, brightness and sharpness, so you can pick the thresholds by watching them. Keep the screen awake with `isIdleTimerDisabled`.

**Done when:**

- Sliding the phone slowly in a square draws roughly a square that closes near where it started
- The dot stays still when the phone does
- Lifting the phone and setting it down barely moves the dot

## Step 3: Move the Mac cursor

The phone sends each frame's shift and the button state in a small UDP packet. The receiver multiplies the shift by a gain and posts mouse events with `CGEvent`.

- **Link:** if the Swiss Knife fork's link already works, use it. Otherwise send UDP to the Mac's IP on the same Wi-Fi. If the network blocks traffic between devices, as campus Wi-Fi often does, turn on Personal Hotspot and plug the phone into the Mac by USB. The Mac gets an address on the phone's network, and UDP works over the cable.
- **Permissions:** the receiver needs Accessibility permission (System Settings → Privacy & Security → Accessibility) for the terminal you run it from.
- **Gain:** a slider on the phone. Tune it by feel.

**Done when:** the cursor follows your hand and you can park it on a target.

## Step 4: Clicks

With the phone in portrait and its top pointing away from you, make the upper-left area the left button and the upper-right area the right button. Ignore touches everywhere else, since your palm rests there.

- Touch-down sends button down and lifting sends button up, so dragging works. While a button is held, the receiver has to post drag events instead of move events, or drags won't register.
- Ignore motion for about 30 ms after each touch-down so taps don't nudge the cursor.
- A light haptic on touch-down helps you click without looking.

Scrolling can wait. Use the trackpad for it.

## Step 5: Use it

Spend 15 to 30 minutes on normal things: browsing, clicking links, closing tabs, dragging files, selecting text. Try every surface you would actually use it on, and keep a list of anything that annoys you.

Put the knobs in the app and tune them by feel: gain, the confidence cutoff, a small deadband at rest, and the post-tap freeze time.

## The feel test

It's worth moving on to proper testing if:

- The cursor goes where your hand goes, without feeling laggy or floaty
- It stays put when your hand does
- Lifting and setting down doesn't fling it
- Fast flicks rarely lose track
- Clicking doesn't move it
- You can hit small targets, like tab close buttons, without fighting it
- The phone isn't uncomfortably hot after 30 minutes

If most of these hold, run the [test plan](phone-mouse-test-plan.md) to measure and harden it. If one or two fail, start with the matching section:

| What feels wrong | Likely cause | Test plan section |
| --- | --- | --- |
| Tracks only on the mousepad, or not at all | Too little texture, or poor lighting | 1.3, 2.4 |
| Cursor drifts or jitters at rest | Image noise, or too small a deadband | 1.4, 2.3 |
| Loses track on fast moves | Field too small, or frame rate too low | 1.1, 2.3 |
| Same hand motion gives different cursor distances | Sled height changing | 1.2, 4.1 |
| Feels laggy | Capture or link delay | 3.3, 6.1 |
| Turning the phone moves the cursor | Camera sits off-center | 5.2 |
| Lifting flings the cursor | Lift detection | 5.3 |
| Clicks nudge the cursor | Sled flexing | 4.1, 4.2 |
| Gets hot, or the torch dims | Heat | Phase 8 |
