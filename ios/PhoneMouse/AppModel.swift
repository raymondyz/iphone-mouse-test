import SwiftUI

final class AppModel: ObservableObject {
  @Published var settings: Settings {
    didSet {
      guard settings != oldValue else { return }
      settings.save()
      engine.apply(settings)
    }
  }
  @Published private(set) var snapshot = EngineSnapshot()
  @Published private(set) var cameraInfo = CameraInfo()
  @Published private(set) var buttons: Set<MouseButton> = []
  @Published private(set) var touchStats = TouchStats()
  @Published private(set) var hosts: [BluetoothMouse.HostCandidate] = []
  @Published private(set) var hostLink = BluetoothMouse.HostLink()
  /// Recent dot positions in phone points, relative to the canvas center.
  @Published private(set) var trail: [CGPoint] = []
  @Published private(set) var errorMessage: String?

  let engine = MouseEngine()

  /// Phone points of dot travel per cursor point.
  private let trailScale = 0.25
  private let trailLimit = 900
  private var trailOrigin: CGPoint?
  private var started = false
  private var middleFlash = 0

  init() {
    settings = Settings.load()
    engine.onSnapshot = { [weak self] snapshot in
      self?.receive(snapshot)
    }
    engine.onCameraInfo = { [weak self] info in
      self?.cameraInfo = info
    }
    engine.onError = { [weak self] message in
      self?.errorMessage = message
    }
    engine.onHostsChanged = { [weak self] hosts in
      self?.hosts = hosts
    }
    engine.onHostLinkChanged = { [weak self] link in
      self?.hostLink = link
    }
    engine.onRotationCalibrated = { [weak self] vector in
      guard let self else { return }
      self.settings.rotationVectorX = vector.x
      self.settings.rotationVectorY = vector.y
      self.settings.rotationCalibrated = true
      self.settings.rotationCompensation = true
    }
  }

  func start() {
    guard !started else { return }
    started = true
    engine.start(settings)
  }

  func setButton(_ button: MouseButton, down: Bool) {
    if down {
      buttons.insert(button)
    } else if button == .middle {
      // A wheel tap presses and releases at once. Keep it lit a moment so the click shows.
      middleFlash += 1
      let token = middleFlash
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
        guard let self, token == self.middleFlash else { return }
        self.buttons.remove(.middle)
      }
    } else {
      buttons.remove(button)
    }
    engine.setButton(button, down: down)
  }

  func scroll(_ points: CGFloat) {
    engine.scroll(points: Double(points))
  }

  func updateTouchStats(_ stats: TouchStats) {
    if stats != touchStats {
      touchStats = stats
    }
  }

  func resetTrail() {
    trailOrigin = CGPoint(x: snapshot.x, y: snapshot.y)
    trail = []
  }

  /// Count the phone as on the desk where it is now, for when it's stuck lifted or the height
  /// readout has drifted.
  func resetHeight() {
    engine.resetHeight()
  }

  func useCurrentLensPosition() {
    settings.lensPosition = Double(snapshot.lensPosition)
    settings.manualFocus = true
  }

  private func receive(_ snapshot: EngineSnapshot) {
    self.snapshot = snapshot
    let position = CGPoint(x: snapshot.x, y: snapshot.y)
    let origin = trailOrigin ?? position
    trailOrigin = origin
    let point = CGPoint(x: (position.x - origin.x) * trailScale, y: (position.y - origin.y) * trailScale)
    if let last = trail.last, hypot(point.x - last.x, point.y - last.y) < 0.5 {
      return
    }
    trail.append(point)
    if trail.count > trailLimit {
      trail.removeFirst(trail.count - trailLimit)
    }
  }
}
