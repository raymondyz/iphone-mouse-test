import Foundation

enum CameraChoice: String, Codable, CaseIterable, Identifiable {
  case ultraWide
  case wide

  var id: String { rawValue }

  var label: String {
    switch self {
    case .ultraWide: return "Ultra-wide"
    case .wide: return "Main (wide)"
    }
  }
}

enum Transport: String, Codable, CaseIterable, Identifiable {
  /// The phone pairs with the computer as a Bluetooth mouse. Nothing runs on the computer.
  case bluetooth
  /// UDP to the receiver in mac/. Kept as a fallback and for debugging.
  case wifi

  var id: String { rawValue }

  var label: String {
    switch self {
    case .bluetooth: return "Bluetooth mouse"
    case .wifi: return "Wi-Fi receiver"
    }
  }
}

enum MotionSource: String, Codable, CaseIterable, Identifiable {
  /// The camera tracks; the motion sensors fill in when it loses track.
  case cameraAndSensors
  case camera
  /// For surfaces the camera can't track at all, like glass. Coarse: no slow, steady motion.
  case sensors

  var id: String { rawValue }

  var label: String {
    switch self {
    case .cameraAndSensors: return "Camera + motion sensors"
    case .camera: return "Camera only"
    case .sensors: return "Motion sensors only"
    }
  }
}

/// Every knob in the app. Saved to UserDefaults on each change.
struct Settings: Codable, Equatable {
  // Link
  var transport = Transport.bluetooth
  var host = ""
  var port = 9876
  /// Shortest time between Bluetooth motion reports. Button changes always go out at once.
  var reportIntervalMillis = 8.0

  // Camera
  var camera = CameraChoice.ultraWide
  var exposureMicros = 500.0
  var iso = 400.0
  var torchLevel = 1.0
  var manualFocus = false
  var lensPosition = 0.5
  /// Set exposure, ISO and torch automatically, with as little torch as it can (LightController).
  /// The three settings above are then only where it starts.
  var autoLight = false
  /// Mean image brightness auto light aims for, 0 to 255.
  var autoBrightness = 100.0
  /// Longest exposure auto light uses, µs. Longer needs less torch but blurs fast moves.
  var autoMaxExposureMicros = 1000.0
  /// Highest ISO auto light uses before turning the torch up, unless the torch is already full.
  var autoMaxISO = 1600.0
  /// If the tracker's match with the phone at rest falls below this, auto light trades ISO for torch.
  var autoMinRestPeak = 0.6

  // Tracking
  /// Share of the frame's short side that the tracker looks at.
  var regionFraction = 0.9
  /// Minimum correlation peak height to trust a frame's motion.
  var confidenceThreshold = 0.15
  /// Motion smaller than this, in tracker pixels, is held back until it adds up.
  var deadband = 0.1
  /// Hold the cursor still this long after a button press or release or a wheel swipe, so the
  /// touch's push on the phone doesn't nudge it.
  var freezeMillis = 30.0

  // Lift
  /// The phone counts as lifted once the camera is this far above resting on the desk, mm.
  var liftMillimeters = 2.0
  /// Share of its pre-lift sharpness the image needs to count as back on the desk.
  var landingSharpness = 0.6
  /// Lens to desk with the phone resting on its sled, mm. Sets the scale of the camera's height.
  var lensHeightMillimeters = 15.0

  // Buttons
  /// Top share of the screen that holds the L and R buttons. Touches that start below it never click.
  var buttonAreaFraction = 0.5
  /// Contacts with a larger radius than this, in points, count as palm anywhere on the screen.
  var maxFingerRadius = 45.0
  /// Draw a circle under every touch, colored by how it was classified.
  var showTouches = true
  /// After a press, the cursor holds still until the phone has moved this far from where it was,
  /// in tracker pixels, so a tap's nudge can't move it between the clicks of a double-click.
  /// 0 turns the hold off.
  var clickHoldPixels = 3.0
  /// After a click, the hold lasts this long. Match it to the computer's double-click speed.
  var clickHoldMillis = 500.0
  /// The cursor keeps moving through button presses: no click hold, and no freeze after touch for
  /// the buttons. For games and drawing, at the cost of the tap's nudge reaching the cursor.
  var moveWhileClicking = false

  // Scroll wheel
  /// Width of the wheel strip between L and R, as a share of screen width.
  var wheelWidthFraction = 0.16
  /// Finger travel along the wheel per scroll notch, in points.
  var scrollPointsPerNotch = 12.0
  var invertScroll = false

  // Motion sensors
  var motionSource = MotionSource.cameraAndSensors
  /// Subtract the camera's swing when the phone turns. Needs Calibrate rotation first.
  var rotationCompensation = false
  var rotationCalibrated = false
  /// Camera motion per radian of yaw, in tracker pixels along cursor axes, from Calibrate rotation.
  var rotationVectorX = 0.0
  var rotationVectorY = 0.0

  // Cursor
  /// Cursor points per tracker pixel.
  var gain = 2.0
  var acceleration = 0.0
  var swapAxes = false
  var invertX = false
  var invertY = false

  // Display
  var showTrackerView = true

  private static let key = "settings.v1"

  static func load() -> Settings {
    guard let data = UserDefaults.standard.data(forKey: key) else { return Settings() }
    if let settings = try? JSONDecoder().decode(Settings.self, from: data) {
      return settings
    }
    // Saved by a build with fewer settings: keep the saved values and fill the new ones with defaults.
    guard
      let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let defaultData = try? JSONEncoder().encode(Settings()),
      var merged = try? JSONSerialization.jsonObject(with: defaultData) as? [String: Any]
    else {
      return Settings()
    }
    merged.merge(saved) { _, savedValue in savedValue }
    guard
      let mergedData = try? JSONSerialization.data(withJSONObject: merged),
      let settings = try? JSONDecoder().decode(Settings.self, from: mergedData)
    else {
      return Settings()
    }
    return settings
  }

  func save() {
    if let data = try? JSONEncoder().encode(self) {
      UserDefaults.standard.set(data, forKey: Settings.key)
    }
  }

  var manualLight: CameraLight {
    CameraLight(exposureMicros: exposureMicros, iso: iso, torchLevel: torchLevel)
  }
}

/// The subset of settings the camera cares about, so other changes don't touch the device.
struct CameraParams: Equatable {
  var camera: CameraChoice
  /// Nil when auto light sets it.
  var light: CameraLight?
  var manualFocus: Bool
  var lensPosition: Double

  init(_ settings: Settings) {
    camera = settings.camera
    light = settings.autoLight ? nil : settings.manualLight
    manualFocus = settings.manualFocus
    lensPosition = settings.lensPosition
  }
}
