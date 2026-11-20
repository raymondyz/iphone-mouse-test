import SwiftUI
import UIKit

/// Full-screen multi-touch layer. Touches that start in the upper-left or upper-right zone are
/// mouse buttons; everything else (the palm) is ignored.
struct TouchSurface: UIViewRepresentable {
  var buttonAreaFraction: CGFloat
  var gapFraction: CGFloat
  var onButton: (MouseButton, Bool) -> Void

  func makeUIView(context: Context) -> TouchView {
    let view = TouchView()
    updateUIView(view, context: context)
    return view
  }

  func updateUIView(_ view: TouchView, context: Context) {
    view.buttonAreaFraction = buttonAreaFraction
    view.gapFraction = gapFraction
    view.onButton = onButton
  }
}

final class TouchView: UIView {
  var buttonAreaFraction: CGFloat = 0.35
  var gapFraction: CGFloat = 0.06
  var onButton: ((MouseButton, Bool) -> Void)?

  private var touchButtons: [ObjectIdentifier: MouseButton] = [:]
  private var downCounts: [MouseButton: Int] = [:]
  private let haptic = UIImpactFeedbackGenerator(style: .light)

  override init(frame: CGRect) {
    super.init(frame: frame)
    isMultipleTouchEnabled = true
    backgroundColor = .clear
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not used")
  }

  private func zone(at point: CGPoint) -> MouseButton? {
    guard point.y < bounds.height * buttonAreaFraction else { return nil }
    let middle = bounds.width / 2
    let gap = bounds.width * gapFraction
    if point.x < middle - gap { return .left }
    if point.x > middle + gap { return .right }
    return nil
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    for touch in touches {
      guard let button = zone(at: touch.location(in: self)) else { continue }
      touchButtons[ObjectIdentifier(touch)] = button
      let count = (downCounts[button] ?? 0) + 1
      downCounts[button] = count
      if count == 1 {
        haptic.impactOccurred()
        onButton?(button, true)
      }
    }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    release(touches)
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    release(touches)
  }

  private func release(_ touches: Set<UITouch>) {
    for touch in touches {
      guard let button = touchButtons.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
      let count = max((downCounts[button] ?? 1) - 1, 0)
      downCounts[button] = count
      if count == 0 {
        onButton?(button, false)
      }
    }
  }
}
