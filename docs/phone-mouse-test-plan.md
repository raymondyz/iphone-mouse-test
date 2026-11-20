# Phone Optical Mouse: Test Plan

Nov 1, 2026 · Raymond

## Overview

Every risky assumption gets a cheap test before anything depends on it. The optics come first, using recorded video and Python. If the camera can't track desk texture, the app and the sled don't matter.

```mermaid
flowchart TD
  subgraph S1["Stage 1 · Prove the optics (recorded video and Python, no app yet)"]
    P0["0 · Capability survey<br/>cameras, focus, fps, exposure"] --> P1["1 · Optics and lighting<br/>focus, blur, light angle"] --> P2["2 · Motion rig<br/>accuracy, speed, surfaces"]
  end
  S1 --> G1{"Gate 1<br/>4 of 6 surfaces track offline<br/>≤ 2% scale drift, ≥ 0.5 m/s"}
  G1 -- fail --> F1["See fallbacks"]
  G1 -- pass --> S2
  subgraph S2["Stage 2 · Build it on the phone (first app and printed sled)"]
    P3["3 · On-device pipeline<br/>fps, compute, capture lag"] --> P4["4 · Sled mechanics<br/>height, tap stability, glide"] --> P5["5 · IMU fusion<br/>rotation, lift, prediction"]
  end
  S2 --> G2{"Gate 2<br/>≥ 120 fps sustained on the phone<br/>no tap jitter or lift motion"}
  G2 -- fail --> F2["See fallbacks"]
  G2 -- pass --> S3
  subgraph S3["Stage 3 · Make it a mouse (judged against a real mouse)"]
    P6["6 · Latency<br/>link and end to end"] --> P7["7 · Touch input<br/>grip, palm, buttons"] --> P8["8 · Endurance<br/>heat, battery, torch"] --> P9["9 · Usability<br/>vs a real mouse"]
  end
  S3 --> V["Daily driver if pointing is ≥ 80% of a real mouse"]
```

Gate 1 is the one that matters most. It costs a few evenings and some printer time, and it decides whether the camera approach is viable at all.

**Ground truth used throughout**

- **Motion stage:** a bed-slinger 3D printer moves a surface sample under the phone, which sits still in a fixture at sled height. G-code sets exact distance and speed (`G1 Y100 F6000` is 100 mm at 100 mm/s). Optically this is identical to moving the phone. Without a bed-slinger, use a linear rail or a ruler with stop blocks.
- **Reference mouse:** a real optical mouse taped to the sled, with its raw deltas logged on the Mac. This is ground truth for free-hand tests, where the IMU has to feel real motion.
- **Second phone at 240 fps:** films the sled and the screen in one shot for latency. One frame is about 4.2 ms.
- **Printed calibration grid:** a 1 mm grid or checkerboard for scale and distortion.
- **Run logs:** every run writes host-clock timestamps, displacement, correlation confidence, and IMU samples to CSV.

Every threshold below is a starting target. Adjust it once real numbers come in.

## Targets at a glance

Nineteen numbers decide whether this works. Update the Status column as each test runs.

| # | Metric | Starting target | Phase | Status |
| --- | --- | --- | --- | --- |
| 1 | Focus at sled height with manual exposure | Possible on at least one camera | 0 | Not run |
| 2 | Shortest usable exposure | ≤ 200 µs (0.1 mm blur at 0.5 m/s) | 1 | Not run |
| 3 | Usable depth of field | Tracking holds over ±0.5 mm of height change | 1 | Not run |
| 4 | Resolution | ≤ 32 µm per count (≥ 800 CPI) | 1–2 | Not run |
| 5 | Surfaces that track | ≥ 4 of 6 (glass excluded) | 2 | Not run |
| 6 | Scale variation, run to run | ≤ 2% | 2 | Not run |
| 7 | Cross-axis error | ≤ 2 mm per 100 mm stroke | 2 | Not run |
| 8 | Fastest motion without losing track | ≥ 1.0 m/s goal, 0.5 m/s minimum | 2–3 | Not run |
| 9 | Slowest motion detected | ≤ 2 mm/s | 2 | Not run |
| 10 | Jitter at rest | 0 counts over 10 s | 2–3 | Not run |
| 11 | Sustained on-device frame rate | ≥ 120 fps, < 0.1% dropped | 3 | Not run |
| 12 | Processing time per frame | ≤ 2 ms median | 3 | Not run |
| 13 | Cursor motion from a tap | 0 counts with a ≤ 30 ms hold | 4 | Not run |
| 14 | False translation from turning the phone | ≤ 1 mm per 30° | 5 | Not run |
| 15 | Lift and set-down | No cursor motion, 0 false lifts in 5 min | 5 | Not run |
| 16 | Added latency vs a real mouse | Median ≤ 30 ms, p95 ≤ 50 ms | 6 | Not run |
| 17 | Unintended clicks from palm or grip | 0 in 10 min of use | 7 | Not run |
| 18 | 60 min continuous run | No throttling, ≤ 20% battery per hour | 8 | Not run |
| 19 | Pointing throughput vs a real mouse | ≥ 80% | 9 | Not run |

## Phase 0: Device capability survey

One evening with a throwaway Swift app tells you whether your phone can do this, and which camera to build around.

**Setup:** for every camera (wide, ultra-wide, telephoto), dump these properties to a log:

- `minimumFocusDistance`
- Every format's resolution and `videoSupportedFrameRateRanges` (max fps per resolution)
- `minExposureDuration`, the ISO range, and `isExposureModeSupported(.custom)`
- `isLockingFocusWithCustomLensPositionSupported`
- `hasTorch`, and whether the torch stays on while capturing in the highest-fps format

Also request 100 Hz device motion from CoreMotion and count the samples actually delivered over 60 s.

**Pass:** at least one camera offers ≥ 120 fps with custom exposure and locked focus. Its minimum focus distance and field of view decide Phase 1's first question: ultra-wide macro or a close-up lens.

## Phase 1: Optics and lighting bench

Phase 1 picks the camera, lens, sled height, and lighting from recorded video, before any app or sled exists. Use a manual camera app such as Blackmagic Camera to lock focus, shutter, and ISO, then analyze clips in Python with OpenCV.

Three relations drive every choice here. Blur length depends only on speed and exposure time:

$$
\ell_{\text{blur}} = v \, t_{\text{exp}}
$$

The field each frame covers (crop width $W$ in pixels times $s$, the µm per pixel) sets the top speed at $f$ fps. Here $k \approx 0.25$ is the share of the crop a frame can safely shift:

$$
W s \ge \frac{v_{\max}}{k \, f}
$$

At 1 m/s that means a 17 mm field at 240 fps, or 33 mm at 120 fps. Resolution comes from the subpixel precision $\delta$ of the correlation:

$$
\Delta_{\text{count}} = s \, \delta
$$

So use the lowest magnification at which your desk's texture is still resolved. A wider field buys speed, and subpixel correlation keeps resolution: 100 µm per pixel at 0.1 px precision still gives 10 µm counts.

### 1.1 Working distance and scale

**Setup:** set camera-to-surface height with shims (printed 1 mm steps or coins). Try the ultra-wide in macro at its minimum focus distance. Then try the main camera focused at infinity behind a close-up lens, which focuses at roughly its own focal length: plano-convex lenses of about 6, 10, and 15 mm. A clip-on macro lens is fine for a first look.

**Measure:** photograph the calibration grid in each configuration. Record $s$, the field of view in mm, and for the ultra-wide, the radius within which distortion stays under 1%.

**Pass:** at least one configuration resolves your desk's texture with a field near the 17 to 33 mm the speed goal needs. If none does, lower the speed goal or lean on IMU-predicted search (5.4).

### 1.2 Depth of field

**Setup:** at the chosen height, record slow hand slides while stepping the height ±1 mm in 0.25 mm steps.

**Measure:** sharpness (variance of the Laplacian) and correlation confidence (peak-to-sidelobe ratio) at each offset.

**Pass:** confidence stays above your threshold across ±0.5 mm. That margin covers skate wear, uneven desks, and pressing on the phone.

### 1.3 Lighting angle and glare

**Setup:** block room light with a cardboard skirt. Light the surface with a small LED at about 10°, 20°, and 45° from the surface, plus one position beside the lens to mimic the built-in flash.

**Measure:** for each surface and angle, RMS contrast of the high-passed image, the share of clipped pixels, and correlation confidence on a slow slide.

**Pass:** one low angle clearly beats the flash position on contrast, with no clipping on glossy surfaces. Then print a test mirror or light pipe that redirects the real flash to that angle, and check it gets close to the LED result.

### 1.4 Exposure floor

**Setup:** with the best lighting, record the same slide at 1/1000, 1/2000, 1/4000, and 1/8000 s, raising ISO to hold brightness.

**Measure:** image noise (temporal standard deviation over still frames) and correlation confidence at each step.

**Pass:** a trackable image at 200 µs or shorter. If noise fails it first, the fix is more light, not different optics.

## Phase 2: Tracking accuracy on a motion rig

Phase 2 answers the core question with known motion: does correlation recover distance and speed on real desks? Everything still runs offline on recorded clips.

**Rig:** the phone sits fixed above the printer bed in the Phase 1 configuration, with a surface sample taped to the bed. Record at the highest fps. The bed moves along one axis, so rotate the sample 45° and 90° between runs to cover both image axes.

**Stroke program (G-code):**

- 100 mm strokes at 10, 50, 100, and 200 mm/s plus the printer's top speed, five repeats each
- Slow creep at 1, 2, and 5 mm/s
- 10 mm flicks at maximum acceleration
- 30 s stationary

To test speeds beyond the printer, drop every second or third frame from a fast clip. That doubles or triples the per-frame shift, which is what limits speed. Blur doesn't scale this way, which is why 1.4 tests it separately.

### 2.1 Algorithm and crop size

**Compare:** OpenCV `phaseCorrelate`, Vision's `VNTranslationalImageRegistrationRequest` (it runs on the Mac too), and the median of sparse Lucas-Kanade flow. Try crops of 32, 64, 128, and 256 px, with and without 2× downsampling.

**Measure:** error per stroke, failure rate, and time per frame.

**Pass:** pick the cheapest combination that meets 2.2 and 2.3.

### 2.2 Accuracy

**Measure:** for each stroke, measured distance over true distance (scale), its spread across repeats and speeds, and sideways drift on straight strokes.

**Pass:** scale varies ≤ 2% and cross-axis error is ≤ 2 mm per 100 mm. Absolute scale gets calibrated out, so only its consistency matters.

### 2.3 Speed limits and stillness

**Measure:** the fastest stroke with no lost frames, the slowest creep that registers, and counts during the stationary segment.

**Pass:** ≥ 0.5 m/s (goal 1.0), ≤ 2 mm/s detected, and 0 counts at rest after a small deadband.

### 2.4 Surface matrix

Run the full program on six surfaces, plus glass as a known-bad control. Add the desks you actually use.

| Surface | Scale variation | Top speed | Lost frames | Notes |
| --- | --- | --- | --- | --- |
| Wood | | | | |
| Laminate | | | | |
| Cloth mousepad | | | | |
| Printer paper | | | | |
| Glossy white plastic | | | | |
| Dark matte mat | | | | |
| Glass (control) | | | | |

**Pass (Gate 1):** at least 4 of the 6 meet 2.2 and 2.3.

## Phase 3: On-device pipeline

Phase 3 moves the winning algorithm onto the phone and checks that it keeps up in real time with the torch on.

### 3.1 Sustained frame rate

**Setup:** capture in the chosen format with focus, exposure, and torch locked, running the full tracker. Log every frame's presentation timestamp for 5 min.

**Measure:** delivered fps and dropped frames (gaps longer than 1.5 frame periods).

**Pass:** ≥ 120 fps sustained with < 0.1% dropped.

### 3.2 Compute per frame

**Measure:** tracker time per frame with `os_signpost` intervals, viewed in Instruments.

**Pass:** ≤ 2 ms median and ≤ 4 ms at p99, well inside the 4.2 ms frame period at 240 fps.

### 3.3 Capture latency

**Measure:** sample buffer timestamps use the host clock. Subtract each frame's presentation timestamp from the host time when it reaches your delegate, and record the median and p95.

**Pass:** no fixed threshold yet. This is the latency floor, and it sets how far ahead the IMU must predict in 5.4.

### 3.4 Torch flicker and banding

If the torch is PWM-dimmed, very short exposures can show stripes across a rolling-shutter frame. Stripes don't move with the surface, so they pull the correlation toward zero motion.

**Measure:** at each torch level, the frame-to-frame variation in mean brightness, plus a row-mean profile to spot stripes.

**Pass:** mean brightness varies ≤ 2% between frames, with no visible banding. Otherwise use only full torch, or lengthen exposure slightly.

## Phase 4: Sled mechanics

Phase 4 checks that the printed sled holds the optics steady while a hand pushes and taps on it. Print v1 with the Phase 1 standoff height, a lens seat if you use one, the light guide, a skirt, and pockets for PTFE skates.

### 4.1 Height under load

**Setup:** with the grid under the camera, press each screen zone (buttons, scroll, palm area) with a normal tap, then a firm press.

**Measure:** the change in $s$ from the grid image (a height change shows up as a scale change), plus any image shift.

**Pass:** scale changes ≤ 1%, and the height stays inside the ±0.5 mm depth of field from 1.2.

### 4.2 Click jitter

**Setup:** with the sled still, tap each button zone 50 times while logging displacement. Repeat with output frozen for 10, 20, and 30 ms after each touch-down.

**Pass:** 0 counts per tap with a freeze of 30 ms or less.

### 4.3 Glide, stability, and fit

- **Glide:** the pull force to start sliding, measured with a kitchen scale and string, compared with your real mouse. The phone is heavier, so the skates matter more.
- **Rocking:** press each corner. Any wobble means the skate layout needs a fourth foot or a wider stance.
- **Alignment:** the camera's view centers on the window, with no case edge in frame.
- **Light seal:** with the skirt on, mean brightness changes ≤ 5% between room lights on and off.

**Pass:** no rocking, no case edge in frame, a seal within 5%, and a glide that feels close to your real mouse.

## Phase 5: IMU fusion

Phase 5 checks the IMU's three jobs: rotation compensation, lift detection, and hiding latency. Time alignment comes first, because everything else depends on it.

### 5.1 Camera and IMU time alignment

**Setup:** convert CoreMotion and camera timestamps to the same clock. Jerk the sled sharply 20 times, then make a few slow back-and-forth turns.

**Measure:** the offset between accelerometer spikes and the camera's displacement jumps. Confirm it by cross-correlating gyro yaw rate with rotation estimated from video, for example `cv2.estimateAffinePartial2D` on tracked points.

**Pass:** the offset is known to ±2 ms and stays stable across sessions.

### 5.2 Rotation compensation

The camera sits off-center, so turning the phone moves the camera even when your hand doesn't translate. The gyro's rate $\boldsymbol{\omega}$ gives the motion of a chosen reference point:

$$
\mathbf{v}_{\text{ref}} = \mathbf{v}_{\text{cam}} + \boldsymbol{\omega} \times \left(\mathbf{r}_{\text{ref}} - \mathbf{r}_{\text{cam}}\right)
$$

**Setup:** a printed jig with a pivot pin through the sled at the reference point, its base fixed to the desk. Turn ±30° and ±90° at slow and fast rates.

**Measure:** output translation with and without compensation. Also note the turn rate at which translation-only correlation starts failing, since the image itself rotates.

**Pass:** ≤ 1 mm of false translation per 30° with compensation. Try the reference point at the phone's center and under your palm, and keep whichever feels right.

### 5.3 Lift detection

**Setup:** lift the sled 50 times to 2, 5, 10, and 30 mm and set it down, including tilted landings. Candidate signals: accelerometer $z$, the drop in image sharpness, and correlation confidence.

**Measure:** cursor motion during each lift and landing, detection delay, and false lifts during 5 min of fast normal use.

**Pass:** no cursor motion on lift or landing, and 0 false lifts.

### 5.4 IMU prediction

**Setup:** free-hand flicks and stops with the reference mouse taped on. Sync the phone and Mac clocks with timestamped pings first (6.1 uses the same exchange).

**Measure:** camera-only vs fused output against the reference mouse: lag (cross-correlation delay), overshoot when motion stops, and top speed when the IMU pre-shifts the correlation search window.

**Pass:** fusion removes at least half of the 3.3 capture latency, with ≤ 1 mm overshoot at stops.

## Phase 6: Transport and end-to-end latency

Phase 6 measures the number you'll actually feel: time from hand motion to cursor motion, compared with a real mouse on the same screen.

### 6.1 Link latency and loss

**Setup:** in the Swiss Knife fork, test USB, shared Wi-Fi, and peer-to-peer Wi-Fi for 10 min each, once during a large download. Test on the networks you'll really use. Campus Wi-Fi often blocks device-to-device traffic, which is why the USB and peer-to-peer paths matter.

**Measure:** one-way latency as half the round trip of timestamped pings, its p95, and packet loss.

**Pass:** p95 ≤ 10 ms on the link you'll use, with ≤ 0.1% loss.

### 6.2 Motion to photon

**Setup:** the second phone films the sled and the screen together at 240 fps. Make 20 sharp starts from rest. Repeat with your real mouse on the same display and cursor settings.

**Measure:** frames from the first sled movement to the first cursor movement, for both devices.

**Pass:** the phone adds ≤ 30 ms median and ≤ 50 ms p95 over the real mouse.

If it misses, fill in this budget to see where the time goes:

| Stage | From test | Measured (ms) |
| --- | --- | --- |
| Capture to delegate | 3.3 | |
| Tracking | 3.2 | |
| Link | 6.1 | |
| Mac event posting and display | 6.2 minus the rest | |

### 6.3 Bluetooth bridge (later)

**Setup:** if you build the ESP32-S3 or nRF52 bridge, repeat 6.1 and 6.2 through it. Request the shortest BLE connection interval the host allows, since it adds directly to latency. Then plug it into a machine with no companion app.

**Pass:** the same targets as 6.2, and it works as a plain mouse on the second machine.

## Phase 7: Touch input and ergonomics

The screen sits under your palm while your eyes are on the monitor. The main risks are accidental touches and buttons you can't find by feel.

### 7.1 Grip study

**Setup:** use the sled for 5 min each with three grips: palm on the screen, claw on the edges, and fingertips. Log every touch.

**Measure:** where the palm and fingers rest, and which button and scroll zones each grip reaches comfortably.

**Pass:** pick a grip and a zone layout. If the palm has to rest on glass, add a printed palm hump over the lower screen.

### 7.2 Palm rejection

**Setup:** 10 min of normal use with the chosen grip and layout.

**Measure:** unintended clicks and scrolls, counted from the touch log and a screen recording.

**Pass:** 0 unintended clicks.

### 7.3 Buttons and scroll, eyes on the monitor

**Setup:** 100 targeted clicks, 50 double-clicks, 20 drags, and scrolling a long document, all without looking at the phone. Try a printed overlay with raised edges around the zones, and haptic ticks on scroll.

**Measure:** wrong-button rate, double-click success, dropped drags, and scroll overshoot.

**Pass:** ≥ 98% correct clicks, ≥ 95% successful double-clicks, and 0 dropped drags.

## Phase 8: Endurance

A 60 min continuous run at final settings shows whether heat or battery ends a session early.

**Setup:** track continuously inside the sled at room temperature, once on battery and once while charging, since charging adds heat.

**Measure:** log every minute: `ProcessInfo.thermalState`, battery level, delivered fps, tracker time, and whether the torch still runs at your level (iOS can dim or disable it when hot).

**Pass:** thermal state stays nominal or fair, fps and torch never drop, and battery use is ≤ 20% per hour.

**If it fails:** lower the torch level, then the frame rate, then the crop size, and rerun. If the case traps heat, vent the sled near the camera.

## Phase 9: Usability against a real mouse

The final verdict compares the phone with your real mouse and your MacBook trackpad on the same tasks.

### 9.1 Pointing throughput

**Setup:** a standard multi-directional Fitts' law test, from a web tool or a quick page of your own. Use the same target distances and widths for every device, with three sessions each on different days.

**Measure:** throughput and error rate. $D$ is the target distance, $W_e$ the effective target width from your actual hit spread, and $MT$ the movement time:

$$
TP = \frac{\log_2\left(\frac{D}{W_e} + 1\right)}{MT}
$$

**Pass:** the phone's throughput is ≥ 80% of the real mouse's.

### 9.2 Everyday tasks

**Setup:** a timed task set on each device: drag files between folders, select one sentence of text, resize windows, click through a long document, and trace a simple shape in a drawing app.

**Measure:** time and errors per task.

**Pass:** no task takes more than 1.5× as long as with the real mouse.

### 9.3 Daily-driver week

Use it as your only mouse for a week and log every annoyance with a timestamp. Anything that shows up more than once a day becomes the next fix.

## Decision points and fallbacks

Each likely failure has a cheaper fix to try before abandoning the camera approach.

| Where it fails | First fix | Second fix |
| --- | --- | --- |
| No camera focuses at a usable height (Phase 0) | Close-up lens on the main camera | Ultra-wide macro with a taller sled |
| Faint texture or glare (1.3) | Grazing-angle light guide and a full skirt | A mousepad with strong texture |
| Exposure can't get short enough (1.4) | Brighter, lower-angle light and higher ISO | Accept a lower top speed |
| Top speed too low (2.3) | Lower magnification or a higher frame rate | IMU-predicted search window (5.4) |
| Dropped frames or slow tracking (Phase 3) | Smaller crop and downsampling | A Metal implementation |
| Click jitter (4.2) | Stiffer sled and a longer freeze window | Four skates and a wider stance |
| Latency over budget (6.2) | IMU prediction and the USB link | A smaller capture format with late frames discarded |
| Overheating (Phase 8) | Lower torch level and frame rate | An external LED powered from the phone's port |

If Gate 1 fails on the camera itself, the fallback is a PMW3360 sensor and a BLE microcontroller in the case, with the phone as buttons and scroll wheel. Worth running it through Phases 4 to 9 as a baseline either way.
