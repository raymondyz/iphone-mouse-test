import AVFoundation
import UIKit

enum MouseButton: Int, Hashable {
  case left = 0
  case right = 1
}

enum TrackState: String {
  case idle
  case tracking
  case lost
  case lifted
  case frozen
}

/// What the UI shows, published about 15 times a second.
struct EngineSnapshot {
  var fps = 0.0
  var dropped = 0
  var processMillis = 0.0
  var state = TrackState.idle
  var peak: Float = 0
  var brightness: Float = 0
  var sharpness: Float = 0
  var baseBrightness: Float = 0
  var baseSharpness: Float = 0
  /// Cumulative cursor position in points, as sent to the Mac.
  var x = 0.0
  var y = 0.0
  var lensPosition: Float = 0
  var linkStatus = ""
  var thermal = ProcessInfo.ThermalState.nominal
  var preview: CGImage?
}

/// Camera frames in, cursor packets out.
///
/// Per frame: downsample the middle of the frame, phase-correlate it against a keyframe, drop the
/// motion if the phone looks lifted or the match is weak, map image axes to cursor axes, apply
/// gain, and send the running cursor position to the Mac.
final class MouseEngine {
  static let trackerSize = 128

  /// Called on the main thread.
  var onSnapshot: ((EngineSnapshot) -> Void)?
  var onCameraInfo: ((CameraInfo) -> Void)?
  var onError: ((String) -> Void)?

  private let camera = CameraCapture()
  private let sampler = FrameSampler(n: MouseEngine.trackerSize)
  private let correlator = PhaseCorrelator(n: MouseEngine.trackerSize)
  private let sender = UDPSender()
  private let session = UInt32.random(in: 1...UInt32.max)
  /// Re-key once the image has moved this far from the keyframe, in tracker pixels.
  private let rekeyDistance: Float = 8
  /// Frames to ignore after setting the phone down.
  private let settleFrameCount = 3

  // Shared between threads, guarded by `lock`.
  private let lock = NSLock()
  private var settings = Settings()
  private var buttons: UInt8 = 0
  private var lastTouchDown: CFTimeInterval = 0
  private var positionX = 0.0
  private var positionY = 0.0
  private var seq: UInt32 = 0
  private var recalibrateRequested = false

  // Main thread only.
  private var cameraAuthorized = false
  private var appliedCameraParams: CameraParams?

  // Frame queue only.
  private var emittedX: Float = 0
  private var emittedY: Float = 0
  private var settleFrames = 0
  private var baseBrightness: Float = 0
  private var baseSharpness: Float = 0
  private var lastPresentationTime = 0.0
  private var fps = 0.0
  private var speed = 0.0
  private var processMillis = 0.0
  private var dropped = 0
  private var lastPublish: CFTimeInterval = 0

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
  }

  // MARK: - Main thread API

  func start(_ settings: Settings) {
    apply(settings)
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
    sender.configure(host: settings.host, port: settings.port)
    let params = CameraParams(settings)
    if cameraAuthorized && params != appliedCameraParams {
      appliedCameraParams = params
      camera.apply(params)
    }
  }

  func setButton(_ button: MouseButton, down: Bool) {
    let bit = UInt8(1) << UInt8(button.rawValue)
    let packet: MousePacket = lock.withLock {
      if down {
        buttons |= bit
        lastTouchDown = CACurrentMediaTime()
      } else {
        buttons &= ~bit
      }
      return makePacketLocked()
    }
    sender.send(packet.encode())
  }

  func refocus() {
    camera.refocus()
  }

  /// Take the current brightness and sharpness as the on-desk baseline.
  func recalibrate() {
    lock.withLock { recalibrateRequested = true }
  }

  private func currentSettings() -> Settings {
    lock.withLock { settings }
  }

  // MARK: - Frame queue

  private func handleFrame(_ pixelBuffer: CVPixelBuffer, _ time: CMTime) {
    let start = CACurrentMediaTime()
    let (s, touchDown, recalibrate) = lock.withLock { () -> (Settings, CFTimeInterval, Bool) in
      let request = recalibrateRequested
      recalibrateRequested = false
      return (settings, lastTouchDown, request)
    }

    guard let frame = sampler.sample(pixelBuffer, regionFraction: s.regionFraction) else { return }
    let result = correlator.correlate(sampler.image)

    let seconds = time.seconds
    let dt = lastPresentationTime > 0 ? min(max(seconds - lastPresentationTime, 1e-4), 0.25) : 1.0 / 120
    lastPresentationTime = seconds
    fps = fps == 0 ? 1 / dt : fps + (1 / dt - fps) * 0.05

    // Lift detection against a slowly adapting on-desk baseline.
    if recalibrate || baseBrightness == 0 {
      baseBrightness = frame.brightness
      baseSharpness = frame.sharpness
    }
    let lifted = frame.brightness < baseBrightness * Float(s.liftBrightnessRatio)
      || frame.sharpness < baseSharpness * Float(s.liftSharpnessRatio)
    updateBaselines(frame, lifted: lifted, dt: dt)

    let threshold = Float(s.confidenceThreshold)
    var state: TrackState
    var moveX: Float = 0
    var moveY: Float = 0

    if lifted {
      state = .lifted
      rekey()
      settleFrames = settleFrameCount
    } else if let result, result.peak >= threshold {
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
        let distance = (result.dx * result.dx + result.dy * result.dy).squareRoot()
        if distance > rekeyDistance || result.peak < 2 * threshold {
          correlator.promoteCurrentToKey()
          emittedX -= result.dx
          emittedY -= result.dy
        }
      }
    } else {
      state = result == nil ? .idle : .lost
      rekey()
    }

    if start - touchDown < s.freezeMillis / 1000 {
      moveX = 0
      moveY = 0
      if state == .tracking { state = .frozen }
    }

    // Image axes to cursor axes, for the back camera with the phone face up and its top pointing
    // away from you. The toggles fix it if this guess is wrong for your phone.
    var cursorX = Double(moveY)
    var cursorY = Double(-moveX)
    if s.swapAxes { swap(&cursorX, &cursorY) }
    if s.invertX { cursorX = -cursorX }
    if s.invertY { cursorY = -cursorY }

    let magnitude = (cursorX * cursorX + cursorY * cursorY).squareRoot()
    speed += (magnitude / dt - speed) * 0.2
    let factor = s.gain * (1 + s.acceleration * min(speed / 1000, 4))
    cursorX *= factor
    cursorY *= factor

    let packet: MousePacket = lock.withLock {
      positionX += cursorX
      positionY += cursorY
      return makePacketLocked()
    }
    sender.send(packet.encode())

    processMillis += ((CACurrentMediaTime() - start) * 1000 - processMillis) * 0.05
    publishIfDue(start, frame: frame, state: state, peak: result?.peak ?? 0, showPreview: s.showTrackerView)
  }

  private func rekey() {
    correlator.promoteCurrentToKey()
    emittedX = 0
    emittedY = 0
  }

  /// The baseline rises quickly and falls slowly while on the desk, and drifts very slowly while
  /// lifted, so moving onto a darker surface can't leave the phone stuck in "lifted".
  private func updateBaselines(_ frame: FrameSampler.Frame, lifted: Bool, dt: Double) {
    func blend(_ base: inout Float, _ value: Float) {
      let tau = lifted ? 3.0 : (value > base ? 0.1 : 1.0)
      let alpha = Float(1 - exp(-dt / tau))
      base += (value - base) * alpha
    }
    blend(&baseBrightness, frame.brightness)
    blend(&baseSharpness, frame.sharpness)
  }

  private func makePacketLocked() -> MousePacket {
    seq &+= 1
    return MousePacket(buttons: buttons, session: session, seq: seq, x: positionX, y: positionY)
  }

  private func publishIfDue(_ now: CFTimeInterval, frame: FrameSampler.Frame, state: TrackState, peak: Float, showPreview: Bool) {
    guard now - lastPublish >= 1.0 / 15 else { return }
    lastPublish = now

    var snapshot = EngineSnapshot()
    snapshot.fps = fps
    snapshot.dropped = dropped
    snapshot.processMillis = processMillis
    snapshot.state = state
    snapshot.peak = peak
    snapshot.brightness = frame.brightness
    snapshot.sharpness = frame.sharpness
    snapshot.baseBrightness = baseBrightness
    snapshot.baseSharpness = baseSharpness
    (snapshot.x, snapshot.y) = lock.withLock { (positionX, positionY) }
    snapshot.lensPosition = camera.lensPosition
    snapshot.linkStatus = sender.status
    snapshot.thermal = ProcessInfo.processInfo.thermalState
    snapshot.preview = showPreview ? sampler.makePreview() : nil

    DispatchQueue.main.async { [weak self] in
      self?.onSnapshot?(snapshot)
    }
  }
}
