import AVFoundation
import simd
import UIKit

enum MouseButton: Int, Hashable {
  case left = 0
  case right = 1
  case middle = 2
}

enum TrackState: String {
  case idle
  case tracking
  case lost
  case lifted
  case frozen
  /// The motion sensors are supplying the motion.
  case inertial
  /// After a click: the cursor holds still until the phone clearly moves.
  case held
}

/// What the UI shows, published about 15 times a second.
struct EngineSnapshot {
  var fps = 0.0
  var dropped = 0
  var processMillis = 0.0
  var state = TrackState.idle
  var peak: Float = 0
  var brightness: Float = 0
  /// Tracker match strength with the phone at rest, nil if it hasn't been at rest lately.
  var restPeak: Double?
  /// Exposure, ISO and torch in use, and whether auto light chose them.
  var light = CameraLight(exposureMicros: 0, iso: 0, torchLevel: 0)
  var autoLight = false
  /// Fine detail shared with the last frame (FocusMeter), and its value on the desk before the
  /// last lift.
  var sharpness: Float = 0
  var referenceSharpness: Float = 0
  /// FocusMeter's match, and its value on the desk before the last lift.
  var focusMatch: Float = 0
  var referenceMatch: Float = 0
  /// Camera height above resting on the desk, mm: the best estimate, then from each source.
  var height = 0.0
  var imuHeight = 0.0
  var cameraHeight: Double?
  /// Cumulative cursor position in points, as sent to the Mac.
  var x = 0.0
  var y = 0.0
  var lensPosition: Float = 0
  var linkStatus = ""
  var thermal = ProcessInfo.ThermalState.nominal
  var preview: CGImage?
  var sensorRate = 0.0
  /// Millimeters of phone travel per tracker pixel, learned from camera-tracked strokes.
  var millimetersPerPixel = 0.0
  var learnedStrokes = 0
  /// How well camera and motion-sensor stroke directions agree, -1 to 1.
  var sensorAgreement = 0.0
  /// Instructions or the result while Calibrate rotation runs.
  var calibrationMessage: String?
}

/// Camera frames in, cursor packets out.
///
/// Per frame: downsample the middle of the frame, phase-correlate it against a keyframe, drop the
/// motion if the phone is lifted (LiftDetector) or the match is weak, map image axes to cursor
/// axes, apply gain, and send the running cursor position to the Mac.
final class MouseEngine {
  static let trackerSize = 128

  /// Called on the main thread.
  var onSnapshot: ((EngineSnapshot) -> Void)?
  var onCameraInfo: ((CameraInfo) -> Void)?
  var onError: ((String) -> Void)?
  var onHostsChanged: (([BluetoothMouse.HostCandidate]) -> Void)?
  var onHostLinkChanged: ((BluetoothMouse.HostLink) -> Void)?
  /// The rotation vector from a finished Calibrate rotation, to store in settings.
  var onRotationCalibrated: ((SIMD2<Double>) -> Void)?

  private let camera = CameraCapture()
  private let motion = MotionSensors()
  private let inertial = InertialTracker()
  private let sampler = FrameSampler(n: MouseEngine.trackerSize)
  private let correlator = PhaseCorrelator(n: MouseEngine.trackerSize)
  private let scaleEstimator = ScaleEstimator(n: MouseEngine.trackerSize)
  private let liftDetector = LiftDetector()
  private let focusMeter = FocusMeter(n: FrameSampler.patchSize)
  private let lightController = LightController()
  private let sender = UDPSender()
  private let bluetooth = BluetoothMouse()
  private let session = UInt32.random(in: 1...UInt32.max)
  /// Re-key once the image has moved this far from the keyframe, in tracker pixels.
  private let rekeyDistance: Float = 8
  /// Frames to ignore after setting the phone down.
  private let settleFrameCount = 3
  /// The phone counts as at rest after this many frames in a row of barely moving.
  private let restFrameCount = 4
  /// Slower than this, in tracker pixels per frame, motion blur barely touches the focus reading.
  private let steadySpeed: Float = 1.5

  // Shared between threads, guarded by `lock`.
  private let lock = NSLock()
  private var settings = Settings()
  private var buttons: UInt8 = 0
  /// Last button press or release, or wheel touch. The cursor holds still for `freezeMillis` after it.
  /// With Move while clicking on, buttons don't count.
  private var lastTouch: CFTimeInterval = 0
  /// Last touch of any kind. For `freezeMillis` after it, its jolt doesn't count toward a lift.
  private var lastJolt: CFTimeInterval = 0
  /// Click hold: counts presses, so the frame queue knows to measure from zero again.
  private var holdPress = 0
  /// The click hold lasts until then: for good while a button is down, and a moment after a click.
  private var holdUntil: CFTimeInterval = 0
  /// The phone moved past the click hold since the last press: a drag, not a click.
  private var holdBroken = false
  /// Wheel travel short of a whole notch, in notches.
  private var scrollRemainder = 0.0
  /// Notches scrolled since launch, wrapping, for the Wi-Fi packet.
  private var scrollTotal: Int16 = 0
  private var positionX = 0.0
  private var positionY = 0.0
  private var seq: UInt32 = 0
  private var requests = Requests()

  // Main thread only.
  private var cameraAuthorized = false
  private var appliedCameraParams: CameraParams?

  // Frame queue only.
  private var emittedX: Float = 0
  private var emittedY: Float = 0
  /// How far the phone moved since the last press, while the click hold is on, in tracker pixels
  /// along cursor axes.
  private var holdOffset = SIMD2<Double>.zero
  private var holdPressSeen = 0
  /// Last frame's shift from the keyframe, nil after re-keying from scratch.
  private var lastOffset: SIMD2<Float>?
  private var restFrames = 0
  /// Tracker match strength with the phone at rest, averaged, and when it was last measured.
  private var restPeak: Double?
  private var restPeakTime = 0.0
  private var settleFrames = 0
  private var lastPresentationTime = 0.0
  private var fps = 0.0
  private var speed = 0.0
  private var processMillis = 0.0
  private var dropped = 0
  private var lastPublish: CFTimeInterval = 0
  private var calibration: RotationCalibration?
  private var calibrationMessage: String?
  private var calibrationMessageUntil: CFTimeInterval = 0
  /// The last frame was on the desk with the camera matching. A click while it isn't resets the
  /// height.
  private var wasTracking = false

  /// What the main thread asked for since the last frame.
  private struct Requests {
    var calibrateRotation = false
    var resetScale = false
    var resetHeight = false
    /// A button went down.
    var clicked = false
  }

  private struct RotationCalibration {
    var startsAt: CFTimeInterval
    var endsAt: CFTimeInterval
    var yawSquared = 0.0
    var yawTimesStep = SIMD2<Double>.zero
    var frames = 0
    var trackedFrames = 0
  }

  init() {
    camera.onFrame = { [unowned self] pixelBuffer, time in
      self.handleFrame(pixelBuffer, time)
    }
    camera.onDrop = { [unowned self] in
      self.dropped += 1
    }
    camera.onInfo = { [weak self] info in
      DispatchQueue.main.async { self?.onCameraInfo?(info) }
    }
    camera.onError = { [weak self] message in
      DispatchQueue.main.async { self?.onError?(message) }
    }
    bluetooth.onHostsChanged = { [weak self] hosts in
      self?.onHostsChanged?(hosts)
    }
    bluetooth.onHostLinkChanged = { [weak self] link in
      self?.onHostLinkChanged?(link)
    }
  }

  // MARK: - Main thread API

  func start(_ settings: Settings) {
    apply(settings)
    motion.start()
    AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
      DispatchQueue.main.async {
        guard let self else { return }
        guard granted else {
          self.onError?("Camera access is off. Turn it on in Settings › Privacy & Security › Camera.")
          return
        }
        self.cameraAuthorized = true
        self.apply(self.currentSettings())
      }
    }
  }

  func apply(_ settings: Settings) {
    lock.withLock { self.settings = settings }
    let useBluetooth = settings.transport == .bluetooth
    sender.configure(host: useBluetooth ? "" : settings.host, port: settings.port)
    bluetooth.configure(enabled: useBluetooth, reportIntervalMillis: settings.reportIntervalMillis)
    let params = CameraParams(settings)
    if cameraAuthorized && params != appliedCameraParams {
      appliedCameraParams = params
      camera.apply(params)
    }
  }

  func setButton(_ button: MouseButton, down: Bool) {
    let bit = UInt8(1) << UInt8(button.rawValue)
    let (packet, transport) = lock.withLock { () -> (MousePacket, Transport) in
      let now = CACurrentMediaTime()
      // Letting go jolts the phone too.
      lastJolt = now
      if !settings.moveWhileClicking {
        lastTouch = now
      }
      if down {
        buttons |= bit
        requests.clicked = true
        holdPress += 1
        holdBroken = false
        holdUntil = .infinity
      } else {
        buttons &= ~bit
        // After a click, keep holding through the double-click time. After a drag, don't.
        if buttons == 0 {
          holdUntil = holdBroken ? 0 : now + settings.clickHoldMillis / 1000
        }
      }
      return (makePacketLocked(), settings.transport)
    }
    switch transport {
    case .bluetooth:
      bluetooth.setButtons(packet.buttons)
    case .wifi:
      sender.send(packet.encode())
    }
  }

  /// A swipe along the scroll wheel, in points, positive when the finger moves toward the top of
  /// the screen, like rolling a wheel away from you. Zero means a finger just landed on the wheel.
  /// Either way the cursor holds still for a moment, as after a button press, so the swipe's push
  /// on the phone doesn't nudge it.
  func scroll(points: Double) {
    let (notches, packet, transport) = lock.withLock { () -> (Int, MousePacket?, Transport) in
      lastTouch = CACurrentMediaTime()
      lastJolt = lastTouch
      let delta = (settings.invertScroll ? -points : points) / max(settings.scrollPointsPerNotch, 1)
      // Start from zero on a new touch or a change of direction, so turning back takes a whole
      // notch instead of unwinding the leftover, and a trembling finger can't tick back and forth.
      if delta == 0 || (delta > 0) != (scrollRemainder > 0) {
        scrollRemainder = 0
      }
      scrollRemainder += delta
      let notches = Int(scrollRemainder.rounded(.towardZero))
      guard notches != 0 else { return (0, nil, settings.transport) }
      scrollRemainder -= Double(notches)
      scrollTotal &+= Int16(truncatingIfNeeded: notches)
      return (notches, makePacketLocked(), settings.transport)
    }
    guard let packet else { return }
    switch transport {
    case .bluetooth:
      bluetooth.scroll(notches)
    case .wifi:
      sender.send(packet.encode())
    }
  }

  func refocus() {
    camera.refocus()
  }

  /// For a Mac on the same Apple ID, which won't list the phone in its Bluetooth settings.
  func findHosts() {
    bluetooth.findHosts()
  }

  func connectHost(_ id: UUID) {
    bluetooth.connectHost(id)
  }

  func forgetHost() {
    bluetooth.forgetHost()
  }

  /// Two seconds to get ready, then three of twisting the phone around the palm. The result comes
  /// back through `onRotationCalibrated`.
  func startRotationCalibration() {
    lock.withLock { requests.calibrateRotation = true }
  }

  /// Forget the learned camera-to-sensor scale and start again from the default.
  func resetSensorScale() {
    lock.withLock { requests.resetScale = true }
  }

  /// Count the phone as on the desk right where it is, at height zero. A click does the same
  /// whenever the phone isn't tracking.
  func resetHeight() {
    lock.withLock {
      requests.resetHeight = true
      // The tap jolts the phone: hold the cursor still, as after a click, and don't let the jolt
      // count toward a lift.
      lastTouch = CACurrentMediaTime()
      lastJolt = lastTouch
    }
  }

  private func currentSettings() -> Settings {
    lock.withLock { settings }
  }

  // MARK: - Frame queue

  private func handleFrame(_ pixelBuffer: CVPixelBuffer, _ time: CMTime) {
    let start = CACurrentMediaTime()
    let (s, touchTime, joltTime, holding, press, requests) = lock.withLock {
      () -> (Settings, CFTimeInterval, CFTimeInterval, Bool, Int, Requests) in
      let requests = self.requests
      self.requests = Requests()
      let holding = !settings.moveWhileClicking && !holdBroken && start < holdUntil
      return (settings, lastTouch, lastJolt, holding, holdPress, requests)
    }
    if requests.resetScale {
      inertial.resetScale()
    }
    // A click while the phone isn't tracking, stuck lifted say, puts it back on the desk where it
    // is. The click itself still goes through.
    if requests.resetHeight || (requests.clicked && !wasTracking) {
      liftDetector.resetHeight()
    }

    guard let frame = sampler.sample(pixelBuffer, regionFraction: s.regionFraction) else { return }
    let result = correlator.correlate(sampler.image)
    let scaleStep = scaleEstimator.step(correlator.currentSpectrum)

    let seconds = time.seconds
    let dt = lastPresentationTime > 0 ? min(max(seconds - lastPresentationTime, 1e-4), 0.25) : 1.0 / 120
    lastPresentationTime = seconds
    fps = fps == 0 ? 1 / dt : fps + (1 / dt - fps) * 0.05

    let threshold = Float(s.confidenceThreshold)
    let trackable = result.map { $0.peak >= threshold } ?? false
    // How far the image moved since the last frame, in tracker pixels: the keyframe is the last
    // frame whenever lastOffset is nil.
    let frameShift = result.map { SIMD2($0.dx, $0.dy) - (lastOffset ?? .zero) } ?? .zero
    let focus = focusMeter.measure(sampler.patch, shift: frameShift * sampler.scale) ?? FocusMeter.Reading(detail: 0, match: 0)
    let frozen = start - touchTime < s.freezeMillis / 1000
    // With Move while clicking on, a click doesn't freeze the cursor, but its jolt still isn't a lift.
    let jolted = start - joltTime < s.freezeMillis / 1000
    let samples = motion.drain()
    let lifted = liftDetector.update(
      samples: samples,
      sign: inertial.sign,
      frame: LiftDetector.Frame(
        dt: dt,
        trackable: trackable,
        sharpness: focus.detail,
        focusMatch: focus.match,
        steady: simd_length(frameShift) < steadySpeed,
        scaleStep: scaleStep,
        frozen: jolted
      ),
      config: LiftDetector.Config(
        liftMillimeters: s.liftMillimeters,
        landingSharpness: s.landingSharpness,
        lensHeightMillimeters: s.lensHeightMillimeters,
        useCamera: s.motionSource != .sensors
      )
    )
    wasTracking = !lifted && trackable

    var state: TrackState
    var moveX: Float = 0
    var moveY: Float = 0

    if lifted {
      state = .lifted
      rekey()
      settleFrames = settleFrameCount
    } else if let result, trackable {
      state = .tracking
      if settleFrames > 0 {
        settleFrames -= 1
        rekey()
      } else {
        // Emit only what has moved past the deadband since the last emit, so slow motion
        // still gets through once it adds up.
        let deltaX = result.dx - emittedX
        let deltaY = result.dy - emittedY
        let deadband = Float(s.deadband)
        if deltaX * deltaX + deltaY * deltaY >= deadband * deadband {
          moveX = deltaX
          moveY = deltaY
          emittedX = result.dx
          emittedY = result.dy
        }
        // At rest, only noise and flicker spoil the match, so its strength shows whether the
        // image has enough light for auto light.
        let offset = SIMD2(result.dx, result.dy)
        let still = lastOffset.map { simd_length(offset - $0) < 0.05 } ?? false
        restFrames = still ? restFrames + 1 : 0
        lastOffset = offset
        if restFrames >= restFrameCount {
          let sample = Double(correlator.wholePixelPeak(result))
          restPeak = restPeak.map { $0 + (sample - $0) * min(dt / 0.3, 1) } ?? sample
          restPeakTime = seconds
        }
        let distance = (result.dx * result.dx + result.dy * result.dy).squareRoot()
        if distance > rekeyDistance || result.peak < 2 * threshold {
          correlator.promoteCurrentToKey()
          emittedX -= result.dx
          emittedY -= result.dy
          lastOffset = .zero
        }
      }
    } else {
      state = result == nil ? .idle : .lost
      rekey()
    }

    // The motion is still measured while frozen, for the click hold, but not sent.
    if frozen && state == .tracking {
      state = .frozen
    }
    // Lifted or just set down, the image isn't of the desk at its usual distance.
    updateLight(s, time: seconds, brightness: frame.brightness, paused: lifted || settleFrames > 0)

    // Image axes to cursor axes, for the back camera with the phone face up and its top pointing
    // away from you. The toggles fix it if this guess is wrong for your phone.
    var cursorX = Double(moveY)
    var cursorY = Double(-moveX)
    if s.swapAxes { swap(&cursorX, &cursorY) }
    if s.invertX { cursorX = -cursorX }
    if s.invertY { cursorY = -cursorY }

    // Motion sensors: subtract the camera's swing when the phone turns, fill in when the camera
    // loses track, or track alone on surfaces the camera can't see. Everything here is in tracker
    // pixels along cursor axes, before gain.
    let role: InertialTracker.Role
    switch (s.motionSource, state) {
    case _ where frozen:
      role = .hold
    case (_, .lifted):
      role = .hold
    case (.sensors, _):
      role = .fill
    case (.cameraAndSensors, .lost):
      role = .fill
    default:
      role = .observe
    }
    let sensorStep = inertial.process(samples, role: role)
    var cameraStep = SIMD2(cursorX, cursorY)
    let yaw = inertial.yawChange(from: seconds - dt, to: seconds)
    updateRotationCalibration(now: start, yaw: yaw, step: cameraStep, tracking: state == .tracking, requested: requests.calibrateRotation)
    // Below about 3°/s, gyro noise would only add creep.
    if s.rotationCompensation && s.rotationCalibrated && state == .tracking && abs(yaw) / dt > 0.05 {
      cameraStep -= yaw * SIMD2(s.rotationVectorX, s.rotationVectorY)
    }
    inertial.observeCamera(cameraStep, dt: dt, time: seconds, valid: role == .observe && state == .tracking)

    var step: SIMD2<Double>
    switch role {
    case .observe:
      step = cameraStep
    case .fill:
      step = sensorStep
      state = .inertial
    case .hold:
      step = .zero
    }

    // Click hold: from a press until a moment after the click, the cursor stays put unless the
    // phone clearly moves, so a tap's nudge can't move it between the clicks of a double-click.
    // Motion inside the hold is dropped, not saved up, so the cursor never jumps when it ends.
    if holding && s.clickHoldPixels > 0 {
      if press != holdPressSeen {
        holdPressSeen = press
        holdOffset = .zero
      }
      // Measured from where the phone was at the press, so a push and its spring-back cancel.
      holdOffset += state == .frozen ? cameraStep : step
      if simd_length(holdOffset) > s.clickHoldPixels {
        // A deliberate move or a drag: let it through from here on.
        lock.withLock {
          if holdPress == press {
            holdBroken = true
          }
        }
      } else {
        step = .zero
        if state == .tracking || state == .inertial {
          state = .held
        }
      }
    }
    cursorX = step.x
    cursorY = step.y

    let magnitude = (cursorX * cursorX + cursorY * cursorY).squareRoot()
    speed += (magnitude / dt - speed) * 0.2
    // Over Bluetooth, the computer applies its own pointer acceleration; ours would stack on top.
    let acceleration = s.transport == .wifi ? s.acceleration : 0
    let factor = s.gain * (1 + acceleration * min(speed / 1000, 4))
    cursorX *= factor
    cursorY *= factor

    let packet: MousePacket = lock.withLock {
      positionX += cursorX
      positionY += cursorY
      return makePacketLocked()
    }
    switch s.transport {
    case .bluetooth:
      if cursorX != 0 || cursorY != 0 {
        bluetooth.move(dx: cursorX, dy: cursorY)
      }
    case .wifi:
      sender.send(packet.encode())
    }

    processMillis += ((CACurrentMediaTime() - start) * 1000 - processMillis) * 0.05
    publishIfDue(start, frame: frame, focus: focus, state: state, peak: result?.peak ?? 0, settings: s)
  }

  private func rekey() {
    correlator.promoteCurrentToKey()
    emittedX = 0
    emittedY = 0
    lastOffset = nil
    restFrames = 0
  }

  /// Runs auto light, or stops it when it's turned off.
  private func updateLight(_ s: Settings, time: Double, brightness: Float, paused: Bool) {
    guard s.autoLight else {
      lightController.stop()
      return
    }
    guard let limits = camera.info else { return }
    let config = LightController.Config(
      brightness: s.autoBrightness,
      maxExposureMicros: s.autoMaxExposureMicros,
      maxISO: s.autoMaxISO,
      minRestPeak: s.autoMinRestPeak
    )
    let light = lightController.isRunning
      ? lightController.update(time: time, brightness: brightness, restPeak: currentRestPeak(at: time), paused: paused, config: config, limits: limits)
      : lightController.start(from: s.manualLight, config: config, limits: limits, time: time)
    if let light {
      camera.setAutoLight(light)
    }
  }

  private func currentRestPeak(at time: Double) -> Double? {
    time - restPeakTime < 1 ? restPeak : nil
  }

  /// With the palm still, twisting the phone moves the camera only because it sits off the pivot.
  /// A least-squares fit of camera motion against gyro yaw gives the camera's swing per radian.
  private func updateRotationCalibration(now: CFTimeInterval, yaw: Double, step: SIMD2<Double>, tracking: Bool, requested: Bool) {
    if requested {
      calibration = RotationCalibration(startsAt: now + 2, endsAt: now + 5)
    }
    guard var run = calibration else {
      if now > calibrationMessageUntil {
        calibrationMessage = nil
      }
      return
    }
    if now < run.startsAt {
      calibrationMessage = "Rotation calibration\nKeep your palm still on the desk… \(Int((run.startsAt - now).rounded(.up)))"
      return
    }
    if now < run.endsAt {
      calibrationMessage = "Twist the phone back and forth around your palm… \(Int((run.endsAt - now).rounded(.up)))"
      run.frames += 1
      if tracking {
        run.trackedFrames += 1
        run.yawSquared += yaw * yaw
        run.yawTimesStep += yaw * step
      }
      calibration = run
      return
    }

    calibration = nil
    calibrationMessageUntil = now + 4
    guard run.yawSquared > 0.005, run.trackedFrames * 2 > run.frames else {
      calibrationMessage = "Calibration failed. Twist further, with the camera on a surface it can track."
      return
    }
    let vector = run.yawTimesStep / run.yawSquared
    let millimeters = simd_length(vector) / inertial.scale * 1000
    calibrationMessage = "Rotation calibrated: the pivot is about \(Int(millimeters.rounded())) mm from the camera."
    DispatchQueue.main.async { [weak self] in
      self?.onRotationCalibrated?(vector)
    }
  }

  private func makePacketLocked() -> MousePacket {
    seq &+= 1
    return MousePacket(buttons: buttons, scroll: scrollTotal, session: session, seq: seq, x: positionX, y: positionY)
  }

  private func publishIfDue(_ now: CFTimeInterval, frame: FrameSampler.Frame, focus: FocusMeter.Reading, state: TrackState, peak: Float, settings s: Settings) {
    guard now - lastPublish >= 1.0 / 15 else { return }
    lastPublish = now

    var snapshot = EngineSnapshot()
    snapshot.fps = fps
    snapshot.dropped = dropped
    snapshot.processMillis = processMillis
    snapshot.state = state
    snapshot.peak = peak
    snapshot.brightness = frame.brightness
    snapshot.restPeak = currentRestPeak(at: lastPresentationTime)
    snapshot.light = lightController.light ?? s.manualLight
    snapshot.autoLight = lightController.isRunning
    snapshot.sharpness = focus.detail
    snapshot.referenceSharpness = liftDetector.referenceSharpness
    snapshot.focusMatch = focus.match
    snapshot.referenceMatch = liftDetector.referenceMatch
    snapshot.height = liftDetector.height
    snapshot.imuHeight = liftDetector.imuHeight
    snapshot.cameraHeight = liftDetector.cameraHeight
    (snapshot.x, snapshot.y) = lock.withLock { (positionX, positionY) }
    snapshot.lensPosition = camera.lensPosition
    snapshot.linkStatus = s.transport == .bluetooth ? bluetooth.status : sender.status
    snapshot.thermal = ProcessInfo.processInfo.thermalState
    snapshot.preview = s.showTrackerView ? sampler.makePreview() : nil
    snapshot.sensorRate = inertial.sampleRate
    snapshot.millimetersPerPixel = 1000 / inertial.scale
    snapshot.learnedStrokes = inertial.learnedStrokes
    snapshot.sensorAgreement = inertial.agreement
    snapshot.calibrationMessage = calibrationMessage

    DispatchQueue.main.async { [weak self] in
      self?.onSnapshot?(snapshot)
    }
  }
}
