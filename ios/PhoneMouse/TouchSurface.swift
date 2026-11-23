import SwiftUI
import UIKit

/// What the touch layer has seen, for the on-screen readout.
struct TouchStats: Equatable {
  /// Touches on the screen right now.
  var active = 0
  /// How many of those are being ignored as palm.
  var ignored = 0
  /// Radius of the last touch that clicked or landed on the wheel, in points.
  var lastFingerRadius: CGFloat = 0
  /// Touches iOS cancelled. If this climbs while you grip the phone, iOS itself is dropping touches.
  var cancelled = 0
  /// A finger is swiping the wheel.
  var scrolling = false
}

/// Full-screen multi-touch layer with palm rejection.
///
/// The button area at the top of the screen holds L and R, with the scroll wheel in a strip
/// between them. A tap on the wheel middle-clicks; a swipe along it scrolls. A touch counts only
/// if it starts in the button area and is no bigger than a fingertip. Everything else is ignored:
/// the whole palm area below the buttons, and any large contact anywhere.
struct TouchSurface: UIViewRepresentable {
  var buttonAreaFraction: CGFloat
  var wheelWidthFraction: CGFloat
  /// The wheel starts this far down the screen, below the icons at the top of its strip.
  var wheelTop: CGFloat
  var maxFingerRadius: CGFloat
  var showTouches: Bool
  var onButton: (MouseButton, Bool) -> Void
  /// Wheel swipes, in points, positive when the finger moves toward the top of the screen. Zero
  /// when a finger first lands on the wheel.
  var onScroll: (CGFloat) -> Void
  var onStats: (TouchStats) -> Void

  func makeUIView(context: Context) -> TouchView {
    let view = TouchView()
    updateUIView(view, context: context)
    return view
  }

  func updateUIView(_ view: TouchView, context: Context) {
    view.buttonAreaFraction = buttonAreaFraction
    view.wheelWidthFraction = wheelWidthFraction
    view.wheelTop = wheelTop
    view.maxFingerRadius = maxFingerRadius
    view.showTouches = showTouches
    view.onButton = onButton
    view.onScroll = onScroll
    view.onStats = onStats
  }
}

final class TouchView: UIView {
  var buttonAreaFraction: CGFloat = 0.5
  var wheelWidthFraction: CGFloat = 0.16
  var wheelTop: CGFloat = 0
  var maxFingerRadius: CGFloat = 45
  var showTouches = true {
    didSet {
      guard !showTouches else { return }
      markers.values.forEach { $0.removeFromSuperlayer() }
      markers.removeAll()
    }
  }
  var onButton: ((MouseButton, Bool) -> Void)?
  var onScroll: ((CGFloat) -> Void)?
  var onStats: ((TouchStats) -> Void)?

  /// A wheel touch that moves further than this is a swipe, not a tap.
  private static let tapSlop: CGFloat = 10
  /// A wheel touch held longer than this without moving does nothing when lifted.
  private static let tapDuration: TimeInterval = 0.3

  private struct WheelTouch {
    var start: CGPoint
    var startTime: TimeInterval
    var lastY: CGFloat
    var scrolling = false
  }

  private enum Role {
    case button(MouseButton)
    case wheel(WheelTouch)
    case palm
    case tooLarge
  }

  private enum Zone {
    case button(MouseButton)
    case wheel
  }

  private var roles: [ObjectIdentifier: Role] = [:]
  private var markers: [ObjectIdentifier: CAShapeLayer] = [:]
  private var downCounts: [MouseButton: Int] = [:]
  private var stats = TouchStats()
  private let haptic = UIImpactFeedbackGenerator(style: .light)

  override init(frame: CGRect) {
    super.init(frame: frame)
    isMultipleTouchEnabled = true
    backgroundColor = .clear
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not used")
  }

  private func zone(at point: CGPoint) -> Zone? {
    guard point.y < bounds.height * buttonAreaFraction else { return nil }
    let middle = bounds.width / 2
    let half = bounds.width * wheelWidthFraction / 2
    if point.x < middle - half { return .button(.left) }
    if point.x > middle + half { return .button(.right) }
    return point.y >= wheelTop ? .wheel : nil
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    for touch in touches {
      let id = ObjectIdentifier(touch)
      let point = touch.location(in: self)
      let role: Role
      if touch.majorRadius > maxFingerRadius {
        role = .tooLarge
      } else {
        switch zone(at: point) {
        case .button(let button):
          role = .button(button)
          stats.lastFingerRadius = touch.majorRadius
          press(button)
        case .wheel:
          role = .wheel(WheelTouch(start: point, startTime: touch.timestamp, lastY: point.y))
          stats.lastFingerRadius = touch.majorRadius
          onScroll?(0)
        case nil:
          role = .palm
        }
      }
      roles[id] = role
      updateMarker(id, touch: touch, role: role)
    }
    publish()
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
    var changed = false
    for touch in touches {
      let id = ObjectIdentifier(touch)
      guard var role = roles[id] else { continue }
      switch role {
      case .button(let button) where touch.majorRadius > maxFingerRadius:
        // A contact that spreads past fingertip size, like a palm rolling into a button, stops clicking.
        role = .tooLarge
        release(button)
        changed = true
      case .wheel where touch.majorRadius > maxFingerRadius:
        role = .tooLarge
        changed = true
      case .wheel(var wheel):
        let point = touch.location(in: self)
        if !wheel.scrolling && hypot(point.x - wheel.start.x, point.y - wheel.start.y) > Self.tapSlop {
          wheel.scrolling = true
          changed = true
        }
        if wheel.scrolling {
          // From where the finger landed, so the first notch doesn't wait for the slop to pass.
          onScroll?(wheel.lastY - point.y)
          wheel.lastY = point.y
        }
        role = .wheel(wheel)
      default:
        break
      }
      roles[id] = role
      updateMarker(id, touch: touch, role: role)
    }
    if changed {
      publish()
    }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    finish(touches, cancelled: false)
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    finish(touches, cancelled: true)
  }

  private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
    for touch in touches {
      let id = ObjectIdentifier(touch)
      switch roles.removeValue(forKey: id) {
      case .button(let button)?:
        release(button)
      case .wheel(let wheel)? where !cancelled && !wheel.scrolling && touch.timestamp - wheel.startTime < Self.tapDuration:
        // A tap on the wheel: a middle click.
        press(.middle)
        release(.middle)
      default:
        break
      }
      markers.removeValue(forKey: id)?.removeFromSuperlayer()
    }
    if cancelled {
      stats.cancelled += touches.count
    }
    publish()
  }

  private func press(_ button: MouseButton) {
    let count = (downCounts[button] ?? 0) + 1
    downCounts[button] = count
    if count == 1 {
      haptic.impactOccurred()
      onButton?(button, true)
    }
  }

  private func release(_ button: MouseButton) {
    let count = max((downCounts[button] ?? 1) - 1, 0)
    downCounts[button] = count
    if count == 0 {
      onButton?(button, false)
    }
  }

  private func publish() {
    stats.active = roles.count
    stats.ignored = 0
    stats.scrolling = false
    for role in roles.values {
      switch role {
      case .palm, .tooLarge:
        stats.ignored += 1
      case .wheel(let wheel) where wheel.scrolling:
        stats.scrolling = true
      case .button, .wheel:
        break
      }
    }
    onStats?(stats)
  }

  // MARK: - Touch circles

  private func updateMarker(_ id: ObjectIdentifier, touch: UITouch, role: Role) {
    guard showTouches else { return }
    let marker: CAShapeLayer
    if let existing = markers[id] {
      marker = existing
    } else {
      marker = CAShapeLayer()
      marker.lineWidth = 2
      layer.addSublayer(marker)
      markers[id] = marker
    }
    let point = touch.location(in: self)
    let radius = max(touch.majorRadius, 10)
    let color = color(for: role)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    marker.path = UIBezierPath(ovalIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)).cgPath
    marker.strokeColor = color.cgColor
    marker.fillColor = color.withAlphaComponent(0.15).cgColor
    CATransaction.commit()
  }

  private func color(for role: Role) -> UIColor {
    switch role {
    case .button: return .systemGreen
    case .wheel(let wheel): return wheel.scrolling ? .systemBlue : .systemGreen
    case .palm: return .systemGray
    case .tooLarge: return .systemRed
    }
  }
}
