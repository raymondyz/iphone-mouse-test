import Foundation

/// Decides when the phone is lifted, from two measurements of the camera's height above the desk.
/// Neither depends on room light.
///
/// - The motion sensors: upward acceleration, added up twice. Sure about quick lifts and about the
///   bump of setting the phone down, but blind to slow lifts, and it drifts after a second or so
///   in the air.
/// - The camera: how much the desk texture shrank (ScaleEstimator). Catches slow lifts, but loses
///   track once a lift gets high enough to blur the image.
///
/// Near the desk the camera has the final say whenever it can measure, since it isn't fooled by
/// the jiggle of sliding; the motion sensors decide when it can't. The phone counts as lifted
/// once the camera rose past the lift-off distance. It counts as down again once the height is
/// back under half that and the image is back in focus (FocusMeter), compared with how sharp it
/// was just before the lift.
///
/// Focus can't rely on the image going dark in the air: under room light with a dim torch, a
/// lifted camera still sees a bright, blurred view it can track. That's why focus comes from
/// fine detail that repeats from frame to frame, which neither the blurred view nor noise has.
/// Call only from the camera's frame queue.
final class LiftDetector {
  struct Config {
    /// Height that counts as lifted, mm.
    var liftMillimeters: Double
    /// Share of the pre-lift sharpness the image needs to count as back on the desk.
    var landingSharpness: Double
    /// Lens to desk, with the phone resting on its sled, mm.
    var lensHeightMillimeters: Double
    /// False on surfaces the camera can't see (Motion sensors only): the motion sensors decide alone.
    var useCamera: Bool
  }

  struct Frame {
    var dt: Double
    /// The tracker matched this frame against the last one.
    var trackable: Bool
    /// From FocusMeter: fine detail shared with the last frame, over brightness.
    var sharpness: Float
    /// From FocusMeter: the shared detail's share of all fine detail, 0 to 1.
    var focusMatch: Float
    /// Moving slowly enough that motion blur doesn't spoil the sharpness. The pre-lift reference
    /// only comes from such frames, so a quick slide just before a lift can't lower the bar.
    var steady: Bool
    /// From ScaleEstimator: change in log distance since the last frame, nil if unknown.
    var scaleStep: Double?
    /// Just after a tap: the touch's jolt isn't a lift.
    var frozen: Bool
  }

  private(set) var lifted = false
  /// Best estimate of the camera's height above the desk, mm.
  private(set) var height = 0.0
  private(set) var imuHeight = 0.0
  /// Nil when the camera can't measure.
  private(set) var cameraHeight: Double?
  /// How sharp the image was on the desk just before the lift.
  private(set) var referenceSharpness: Float = 0
  /// FocusMeter's match on the desk just before the lift.
  private(set) var referenceMatch: Float = 0

  private static let quietAccel = 0.12
  private static let quietRotation = 0.2
  private static let stationarySamples = 4
  /// On the desk, the motion sensors' height and speed fade with this time constant, s, so jiggle
  /// from sliding can't add up into a lift.
  private static let deskFade = 0.3
  /// Same for the camera's height, which drifts much more slowly.
  private static let cameraFade = 2.0
  private static let impactAccel = 4.0
  /// On the desk, a jolt this hard is a tap or a bump, not the start of a lift.
  private static let joltAccel = 8.0
  /// The unfaded sum since the phone was last still is trusted for this long, s.
  private static let excursionTime = 0.6
  private static let maxSpeed = 1.5
  /// After this long in the air, the motion sensors' speed is bled off: it's mostly drift by then.
  private static let airDriftTime = 1.5
  private static let confirmFrames = 2
  /// Upward speed the motion sensors need to see before their height counts on its own, m/s.
  private static let risingSpeed = 0.03
  /// Ultra-wide focal length, mm. Image size goes as 1 / (distance - focal length).
  private static let focalLength = 2.0
  /// Below this match on the desk, noise swamps the fine detail at full resolution, so focus
  /// can't tell the desk from the air: landing then goes by height alone. In simulation, with
  /// at least this much, the image 30 cm up never read over 0.4 of the desk's sharpness.
  static let minFocusMatch: Float = 0.3
  /// In focus this long counts as down, whatever the heights say, s. A slow lift passes through
  /// the mm or two where the desk is still in focus faster than this.
  private static let focusAloneTime = 0.5

  private var lastTime = 0.0
  private var bias = 0.0
  private var quietCount = 0
  /// Upward, m/s.
  private var velocity = 0.0
  private var imuMeters = 0.0
  /// On the desk: the same sum without fading, since the phone was last still. The faded one is
  /// safe against jiggle but comes up short on a real lift, so the lift carries on from this one.
  private var excursionVelocity = 0.0
  private var excursionMeters = 0.0
  private var excursionAge = 0.0
  private var airTime = 0.0
  private var stillTime = 0.0
  /// Log of (lens distance - focal length), relative to resting on the desk.
  private var cameraLog: Double?
  private var risingFrames = 0
  private var landingFrames = 0
  private var focusFrames = 0
  private var fullFocusFrames = 0
  private var focusTime = 0.0
  /// The camera couldn't measure at some point since take-off, so its height may be off.
  private var cameraLostInAir = false
  private var trackingShare = 0.0
  private var needsCamera = false

  /// Feeds the motion samples since the last frame, then one camera frame. Returns `lifted`.
  func update(samples: [MotionSample], sign: Double, frame: Frame, config: Config) -> Bool {
    for sample in samples {
      integrate(sample, sign: sign, frozen: frame.frozen)
    }
    imuHeight = imuMeters * 1000

    // Camera: chain the frame-to-frame size changes into a height.
    let opticalBase = max(config.lensHeightMillimeters - Self.focalLength, 3)
    if config.useCamera, let step = frame.scaleStep {
      // After losing track, carry on from the best estimate so far.
      var log = cameraLog ?? (lifted ? Foundation.log(1 + max(height, 0) / opticalBase) : 0)
      log += step
      if !lifted {
        log *= exp(-frame.dt / Self.cameraFade)
      }
      cameraLog = log
    } else {
      cameraLog = nil
    }
    cameraHeight = cameraLog.map { opticalBase * (exp($0) - 1) }

    let lift = config.liftMillimeters
    if lifted {
      airTime += frame.dt
      height = max(imuHeight, cameraHeight ?? -.infinity)
      if cameraLog == nil {
        cameraLostInAir = true
      }
      // While the camera has tracked the whole lift, its height is the one to go by: the motion
      // sensors drift in the air.
      let low = (cameraLostInAir ? height : cameraHeight ?? height) < lift / 2
      let landing = Float(config.landingSharpness)
      let share = frame.trackable && referenceSharpness > 0 ? frame.sharpness / referenceSharpness : 0
      stillTime = quietCount >= Self.stationarySamples ? stillTime + frame.dt : 0
      focusFrames = share >= landing ? focusFrames + 1 : 0
      // A few mm up, the desk is still nearly in focus. Without the heights to back it up, focus
      // has to be all the way back.
      fullFocusFrames = share >= (1 + landing) / 2 ? fullFocusFrames + 1 : 0
      focusTime = focusFrames > 0 ? focusTime + frame.dt : 0
      let down: Bool
      if needsCamera {
        // Back in focus means back at the height the lens is focused for. Focus can't tell the
        // desk from a mm or two above it, though, so it decides alone only when the heights may
        // have drifted, because the camera lost track in the air, or once it has held for a
        // while. If it never comes back into focus (a smoother patch, say), low and still for a
        // while will do.
        down = (focusFrames >= 2 && low)
          || (cameraLostInAir && fullFocusFrames >= 2 && (stillTime > 0.05 || fullFocusFrames >= 4))
          || focusTime >= Self.focusAloneTime
          || (low && stillTime > 0.5)
      } else {
        down = low
      }
      landingFrames = down ? landingFrames + 1 : 0
      if landingFrames >= Self.confirmFrames {
        land()
      }
    } else {
      height = max(imuHeight, cameraHeight ?? 0)
      let cameraRising = (cameraHeight ?? 0) > lift
      // The motion sensors alone only count while the phone is clearly still going up, faster than
      // sliding jiggle can fake, and only when the camera can't measure or partly agrees.
      let sensorsRising = imuHeight > lift && velocity > Self.risingSpeed && (cameraHeight.map { $0 > lift / 2 } ?? true)
      risingFrames = !frame.frozen && (cameraRising || sensorsRising) ? risingFrames + 1 : 0
      let blend = min(frame.dt / 0.3, 1)
      trackingShare += ((frame.trackable ? 1 : 0) - trackingShare) * blend
      if frame.trackable && frame.steady && !frame.frozen && height < lift / 4 {
        let first = referenceSharpness == 0
        referenceSharpness = first ? frame.sharpness : referenceSharpness + (frame.sharpness - referenceSharpness) * Float(blend)
        referenceMatch = first ? frame.focusMatch : referenceMatch + (frame.focusMatch - referenceMatch) * Float(blend)
      }
      if risingFrames >= Self.confirmFrames {
        takeOff(config)
      }
    }
    return lifted
  }

  /// Counts the phone as down right where it is, at height zero: for when a landing was missed or
  /// the heights drifted. The pre-lift sharpness starts over from the next steady frames too, in
  /// case it came from a sharper spot than this one and that's what kept the phone from landing.
  func resetHeight() {
    land()
    velocity = 0
    excursionVelocity = 0
    referenceSharpness = 0
    referenceMatch = 0
  }

  private func takeOff(_ config: Config) {
    lifted = true
    airTime = 0
    stillTime = 0
    landingFrames = 0
    focusFrames = 0
    fullFocusFrames = 0
    focusTime = 0
    cameraLostInAir = cameraLog == nil
    // Only wait for the image to come back into focus if the camera could see this surface, and
    // its fine detail well enough to tell when it's in focus.
    needsCamera = config.useCamera && trackingShare > 0.5 && referenceSharpness > 0 && referenceMatch >= Self.minFocusMatch
    // Carry on from the unfaded sum. The camera sees slow lifts the motion sensors miss, so
    // start from whichever is higher.
    velocity = max(velocity, excursionVelocity)
    imuMeters = max(imuMeters, excursionMeters, height / 1000)
  }

  private func land() {
    lifted = false
    // Keep the downward speed: the phone may still be slowing to a stop, and that last bit of
    // slowing down would otherwise look like the start of a new lift.
    velocity = min(velocity, 0)
    imuMeters = 0
    imuHeight = 0
    resetExcursion()
    excursionVelocity = velocity
    if cameraLog != nil {
      cameraLog = 0
      cameraHeight = 0
    }
    height = 0
    risingFrames = 0
    landingFrames = 0
  }

  private func integrate(_ sample: MotionSample, sign: Double, frozen: Bool) {
    let dt = lastTime > 0 ? min(max(sample.time - lastTime, 0), 0.05) : 0.01
    lastTime = sample.time
    let quiet = abs(sample.up - bias) < Self.quietAccel && sample.rotation < Self.quietRotation
    quietCount = quiet ? quietCount + 1 : 0
    let stationary = quietCount >= Self.stationarySamples
    if stationary && !lifted {
      bias += (sample.up - bias) * 0.05
    }
    let accel = (sample.up - bias) * sign

    guard lifted else {
      if frozen || abs(accel) > Self.joltAccel {
        velocity = 0
        imuMeters = 0
        resetExcursion()
        return
      }
      if stationary {
        velocity = 0
        resetExcursion()
      } else {
        velocity += accel * dt
        excursionVelocity += accel * dt
        excursionMeters += excursionVelocity * dt
        excursionAge += dt
        if excursionAge > Self.excursionTime {
          // Never still for long: too much drift to trust. Start again from the faded sum.
          excursionVelocity = velocity
          excursionMeters = imuMeters
          excursionAge = 0
        }
      }
      let fade = exp(-dt / Self.deskFade)
      velocity *= fade
      imuMeters = (imuMeters + velocity * dt) * fade
      return
    }

    if velocity < -0.02 && accel > Self.impactAccel {
      // The bump of setting the phone down: it's on something.
      velocity = 0
      imuMeters = 0
      return
    }
    // Held still in the air: not moving, even if the sum says otherwise.
    velocity = stationary ? 0 : velocity + accel * dt
    if airTime > Self.airDriftTime {
      velocity *= exp(-dt / 0.3)
    }
    velocity = min(max(velocity, -Self.maxSpeed), Self.maxSpeed)
    imuMeters = min(max(imuMeters + velocity * dt, -0.02), 0.1)
  }

  private func resetExcursion() {
    excursionVelocity = 0
    excursionMeters = 0
    excursionAge = 0
  }
}
