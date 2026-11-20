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

/// Every knob in the app. Saved to UserDefaults on each change.
struct Settings: Codable, Equatable {
  // Link
  var host = ""
  var port = 9876

  // Camera
  var camera = CameraChoice.ultraWide
  var exposureMicros = 500.0
  var iso = 400.0
  var torchLevel = 1.0
  var manualFocus = false
  var lensPosition = 0.5

  // Tracking
  /// Share of the frame's short side that the tracker looks at.
  var regionFraction = 0.9
  /// Minimum correlation peak height to trust a frame's motion.
  var confidenceThreshold = 0.15
  /// Motion smaller than this, in tracker pixels, is held back until it adds up.
  var deadband = 0.1
  var freezeMillis = 30.0
  /// Treat the phone as lifted when brightness falls below this share of its on-desk value.
  var liftBrightnessRatio = 0.6
  /// Same for sharpness.
  var liftSharpnessRatio = 0.5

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
    guard
      let data = UserDefaults.standard.data(forKey: key),
      let settings = try? JSONDecoder().decode(Settings.self, from: data)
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
}

/// The subset of settings the camera cares about, so other changes don't touch the device.
struct CameraParams: Equatable {
  var camera: CameraChoice
  var exposureMicros: Double
  var iso: Double
  var torchLevel: Double
  var manualFocus: Bool
  var lensPosition: Double

  init(_ settings: Settings) {
    camera = settings.camera
    exposureMicros = settings.exposureMicros
    iso = settings.iso
    torchLevel = settings.torchLevel
    manualFocus = settings.manualFocus
    lensPosition = settings.lensPosition
  }
}
