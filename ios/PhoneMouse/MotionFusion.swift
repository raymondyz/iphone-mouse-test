import CoreMotion
import Foundation
import simd

/// One reading from the motion sensors, already in cursor axes: x toward the phone's right edge,
/// y toward its bottom edge (toward you, with the phone face up and its top pointing away).
struct MotionSample {
  /// Host-clock seconds, the same clock as camera frame timestamps.
  var time: Double
  /// The phone's acceleration in the plane of the screen, gravity removed, m/s².
  var accel: SIMD2<Double>
  /// The phone's acceleration straight up, against gravity, whatever its tilt, m/s².
  var up: Double
  /// Rotation rate about the axis out of the screen (yaw, when the phone lies flat), rad/s.
  var yawRate: Double
  /// Size of the full rotation rate, rad/s.
  var rotation: Double
}

/// Reads the accelerometer and gyro through CoreMotion's sensor fusion, which removes gravity
/// and gyro bias. 100 Hz is the most iOS offers.
final class MotionSensors {
  private let manager = CMMotionManager()
  private let queue = OperationQueue()
  private let lock = NSLock()
  private var pending: [MotionSample] = []

  init() {
    queue.name = "motion"
    queue.maxConcurrentOperationCount = 1
    queue.qualityOfService = .userInteractive
  }

  var isAvailable: Bool {
    manager.isDeviceMotionAvailable
  }

  func start() {
    guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
    manager.deviceMotionUpdateInterval = 1.0 / 100
    manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] motion, _ in
      guard let self, let motion else { return }
      let gravity = 9.80665
      // CoreMotion reports acceleration with the opposite sign to the motion (a phone lying
      // still reads gravity as -1 g out of its screen, the reverse of Android), so the phone's
      // own acceleration is minus userAcceleration. InertialTracker checks the sign against the
      // camera anyway.
      let a = motion.userAcceleration
      let g = motion.gravity
      let r = motion.rotationRate
      let gLength = max((g.x * g.x + g.y * g.y + g.z * g.z).squareRoot(), 1e-6)
      let sample = MotionSample(
        time: motion.timestamp,
        // Device y points out of the phone's top edge; cursor y points toward its bottom edge.
        accel: SIMD2(-a.x, a.y) * gravity,
        // Gravity points down, so up is minus its direction.
        up: (a.x * g.x + a.y * g.y + a.z * g.z) / gLength * gravity,
        yawRate: r.z,
        rotation: (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()
      )
      self.lock.withLock {
        self.pending.append(sample)
        // Nobody draining (camera stopped): keep the latest second only.
        if self.pending.count > 100 {
          self.pending.removeFirst(self.pending.count - 100)
        }
      }
    }
  }

  /// Everything since the last call, oldest first.
  func drain() -> [MotionSample] {
    lock.withLock {
      let samples = pending
      pending.removeAll(keepingCapacity: true)
      return samples
    }
  }
}

/// Fuses the motion sensors with the camera. Call only from the camera's frame queue.
///
/// The accelerometer only senses speeding up and slowing down. Distance needs two integrations,
/// and errors grow fast, so every time the phone is still the velocity is reset to zero (a
/// "zero-velocity update"). That keeps the error to one stroke. It also means slow, steady motion
/// is invisible to the sensors: they're for bridging camera gaps and coarse tracking on surfaces
/// the camera can't see, not for fine pointing.
///
/// The scale between the two (tracker pixels per meter) is learned from strokes the camera tracked
/// from start to finish, by comparing how far each one says the phone went.
final class InertialTracker {
  enum Role {
    /// The camera is the source. Learn bias and scale, and keep its speed for a hand-off.
    case observe
    /// The motion sensors are the source.
    case fill
    /// No motion at all: lifted, or just after a tap.
    case hold
  }

  /// Tracker pixels per meter of phone travel.
  private(set) var scale: Double
  private(set) var learnedStrokes = 0
  /// How well camera and sensor stroke directions agree, -1 to 1. Near 1 is good; negative means
  /// the phone is held in a way the axis mapping doesn't expect.
  private(set) var agreement = 0.0
  private(set) var sampleRate = 0.0
  /// +1, or -1 if camera-tracked strokes show the sensors' sign backwards. Applies to all axes,
  /// vertical included.
  private(set) var sign: Double

  /// About 20 mm of desk across 128 tracker pixels, for the ultra-wide at 1.5 cm.
  private static let defaultScale = 6400.0
  private static let scaleKey = "inertial.scale.v1"
  private static let signKey = "inertial.sign.v1"
  private static let quietAccel = 0.15
  private static let quietRotation = 0.2
  private static let stationarySamples = 6
  private static let strokeEndSamples = 10
  private static let maxSpeed = 3.0
  private static let fillTimeout = 2.0

  private var lastTime = 0.0
  private var bias = SIMD2<Double>.zero
  private var quietCount = 0
  private var yaw = 0.0
  private var yawHistory: [(time: Double, yaw: Double)] = []

  private var cameraVelocity = SIMD2<Double>.zero
  private var lastCameraTime = 0.0
  private var filling = false
  private var fillVelocity = SIMD2<Double>.zero
  private var fillTime = 0.0

  private var strokeActive = false
  private var strokeValid = false
  private var strokeDuration = 0.0
  private var strokeVelocity = SIMD2<Double>.zero
  private var strokeSensors = SIMD2<Double>.zero
  private var strokeCamera = SIMD2<Double>.zero

  /// Strokes that agreed with the camera minus strokes that pointed the opposite way.
  private var signVotes = 0
  private var rateCount = 0
  private var rateStart = 0.0

  init() {
    let saved = UserDefaults.standard.double(forKey: Self.scaleKey)
    scale = saved > 0 ? saved : Self.defaultScale
    sign = UserDefaults.standard.double(forKey: Self.signKey) < 0 ? -1 : 1
  }

  func resetScale() {
    scale = Self.defaultScale
    learnedStrokes = 0
    agreement = 0
    sign = 1
    signVotes = 0
    UserDefaults.standard.removeObject(forKey: Self.scaleKey)
    UserDefaults.standard.removeObject(forKey: Self.signKey)
  }

  /// Feeds new sensor samples. Returns motion from the sensors, in tracker pixels along cursor
  /// axes, when `role` is `.fill`, and zero otherwise.
  func process(_ samples: [MotionSample], role: Role) -> SIMD2<Double> {
    if role != .fill {
      filling = false
      fillVelocity = .zero
    }
    if role != .observe {
      strokeValid = false
    }

    var fill = SIMD2<Double>.zero
    for sample in samples {
      let dt = lastTime > 0 ? min(max(sample.time - lastTime, 0), 0.05) : 0.01
      lastTime = sample.time
      countRate(sample.time)

      yaw += sample.yawRate * dt
      yawHistory.append((sample.time, yaw))
      if yawHistory.count > 150 {
        yawHistory.removeFirst(yawHistory.count - 150)
      }

      let accel = (sample.accel - bias) * sign
      let quiet = simd_length(accel) < Self.quietAccel && sample.rotation < Self.quietRotation
      quietCount = quiet ? quietCount + 1 : 0
      let stationary = quietCount >= Self.stationarySamples
      if stationary {
        bias += (sample.accel - bias) * 0.05
      }
      trackStroke(accel, dt: dt, stationary: stationary)

      guard role == .fill else { continue }
      if !filling {
        // Start from the speed the camera last saw, so a flick that outruns it carries on smoothly.
        filling = true
        fillVelocity = cameraVelocity
        fillTime = 0
        // Camera frames arrive about 15 ms after they're taken, so sensor samples newer than the
        // camera's last frame were already used up while it was tracking. Cover that gap at the
        // hand-off speed, or a flick comes up short.
        let gap = min(max(sample.time - dt - lastCameraTime, 0), 0.05)
        fill += fillVelocity * gap
      }
      // Lifts are LiftDetector's job: the engine stops asking for fill while the phone is up.
      if stationary {
        fillVelocity = .zero
        fillTime = 0
      } else {
        fillVelocity += accel * dt
        fillTime += dt
        if fillTime > Self.fillTimeout {
          // Never saw the phone stop; bleed off whatever drift has built up.
          fillVelocity *= exp(-dt / 0.3)
        }
        let speed = simd_length(fillVelocity)
        if speed > Self.maxSpeed {
          fillVelocity *= Self.maxSpeed / speed
        }
      }
      fill += fillVelocity * dt
    }
    return fill * scale
  }

  /// What the camera saw in the frame taken at `time`, in tracker pixels along cursor axes.
  /// `valid` is false when the camera wasn't tracking.
  func observeCamera(_ step: SIMD2<Double>, dt: Double, time: Double, valid: Bool) {
    guard valid else {
      strokeValid = false
      return
    }
    lastCameraTime = time
    if strokeActive {
      strokeCamera += step
    }
    let velocity = step / max(dt, 1e-3) / scale
    cameraVelocity += (velocity - cameraVelocity) * 0.3
  }

  /// Yaw change between two host-clock times, from the gyro, in radians.
  func yawChange(from start: Double, to end: Double) -> Double {
    yawAt(end) - yawAt(start)
  }

  private func yawAt(_ time: Double) -> Double {
    guard let first = yawHistory.first, let last = yawHistory.last else { return yaw }
    if time <= first.time { return first.yaw }
    if time >= last.time { return last.yaw }
    var index = yawHistory.count - 1
    while index > 0 && yawHistory[index - 1].time > time {
      index -= 1
    }
    let before = yawHistory[index - 1]
    let after = yawHistory[index]
    let span = after.time - before.time
    guard span > 0 else { return after.yaw }
    return before.yaw + (after.yaw - before.yaw) * (time - before.time) / span
  }

  /// A stroke runs from the phone starting to move until it has been still for 100 ms, long
  /// enough for the camera's last frames of that stroke to have arrived.
  private func trackStroke(_ accel: SIMD2<Double>, dt: Double, stationary: Bool) {
    if quietCount == 0 && !strokeActive {
      strokeActive = true
      strokeValid = true
      strokeDuration = 0
      strokeVelocity = .zero
      strokeSensors = .zero
      strokeCamera = .zero
    }
    guard strokeActive else { return }
    strokeDuration += dt
    strokeVelocity = stationary ? .zero : strokeVelocity + accel * dt
    strokeSensors += strokeVelocity * dt
    if quietCount >= Self.strokeEndSamples {
      strokeActive = false
      learnFromStroke()
    }
  }

  private func learnFromStroke() {
    guard strokeValid, strokeDuration > 0.1, strokeDuration < 3 else { return }
    let sensorLength = simd_length(strokeSensors)
    let cameraLength = simd_length(strokeCamera)
    guard sensorLength > 0.003, cameraLength > 20 else { return }
    let cosine = simd_dot(strokeSensors, strokeCamera) / (sensorLength * cameraLength)
    // Strokes pointing straight against the camera's mean the sensors' sign is backwards. Flip it
    // after a few in a row rather than trusting the sign iOS documents.
    if cosine < -0.8 {
      signVotes -= 1
      if signVotes <= -3 {
        sign = -sign
        signVotes = 0
        agreement = 0
        UserDefaults.standard.set(sign, forKey: Self.signKey)
        return
      }
    } else if cosine > 0.8 {
      signVotes = min(signVotes + 1, 3)
    }
    agreement = learnedStrokes == 0 && agreement == 0 ? cosine : agreement + (cosine - agreement) * 0.2
    guard cosine > 0.8 else { return }
    let estimate = simd_dot(strokeCamera, strokeSensors) / (sensorLength * sensorLength)
    guard estimate > scale / 4, estimate < scale * 4 else { return }
    // Quick to settle at first, then steady.
    let weight = max(0.15, 1 / Double(learnedStrokes + 2))
    scale += (estimate - scale) * weight
    learnedStrokes += 1
    if learnedStrokes % 3 == 0 {
      UserDefaults.standard.set(scale, forKey: Self.scaleKey)
    }
  }

  private func countRate(_ time: Double) {
    rateCount += 1
    if rateStart == 0 {
      rateStart = time
    } else if time - rateStart >= 1 {
      sampleRate = Double(rateCount) / (time - rateStart)
      rateCount = 0
      rateStart = time
    }
  }
}
