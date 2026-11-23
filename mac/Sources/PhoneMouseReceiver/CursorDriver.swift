import AppKit
import CoreGraphics

/// Turns phone packets into macOS mouse events. Call everything from one serial queue.
final class CursorDriver {
  private struct ButtonSpec {
    let bit: UInt8
    let button: CGMouseButton
    let down: CGEventType
    let up: CGEventType
    let drag: CGEventType
  }

  private static let buttonSpecs = [
    ButtonSpec(bit: 1, button: .left, down: .leftMouseDown, up: .leftMouseUp, drag: .leftMouseDragged),
    ButtonSpec(bit: 2, button: .right, down: .rightMouseDown, up: .rightMouseUp, drag: .rightMouseDragged),
    ButtonSpec(bit: 4, button: .center, down: .otherMouseDown, up: .otherMouseUp, drag: .otherMouseDragged),
  ]

  private let source = CGEventSource(stateID: .hidSystemState)
  private var session: UInt32?
  private var lastSeq: UInt32 = 0
  private var lastX = 0.0
  private var lastY = 0.0
  private var lastScroll: Int16 = 0
  private var buttons: UInt8 = 0
  /// Our own cursor position, kept in floating point so slow motion isn't rounded away.
  private var cursor = CGPoint.zero
  private var lastMoveTime = 0.0
  private var lastPacketTime = 0.0
  private var clickCount = 0
  private var lastDownTime = 0.0
  private var lastDownPoint = CGPoint.zero
  private var lastDownBit: UInt8 = 0
  private var displays: [CGRect] = []
  private var displaysTime = 0.0
  private var packetCount = 0
  private var lastReport = 0.0
  private var quiet = true
  private var timer: DispatchSourceTimer?

  func handle(_ packet: MousePacket) {
    let now = Self.now()
    lastPacketTime = now
    packetCount += 1
    if quiet {
      quiet = false
      if packet.session == session {
        print("Phone is sending again")
      }
    }

    if packet.session != session {
      // New app launch: start from its current position so the cursor doesn't jump.
      releaseButtons()
      session = packet.session
      lastSeq = packet.seq
      lastX = packet.x
      lastY = packet.y
      lastScroll = packet.scroll
      print("Phone connected (session \(String(packet.session, radix: 16)))")
      setButtons(packet.buttons)
      return
    }

    // UDP can reorder; positions are cumulative, so stale packets can just be dropped.
    guard packet.seq > lastSeq else { return }
    lastSeq = packet.seq
    let dx = packet.x - lastX
    let dy = packet.y - lastY
    lastX = packet.x
    lastY = packet.y
    if dx != 0 || dy != 0 {
      move(dx: dx, dy: dy, now: now)
    }
    // Wrapping subtraction, since the cumulative count wraps around too.
    let notches = packet.scroll &- lastScroll
    lastScroll = packet.scroll
    if notches != 0 {
      scroll(notches)
    }
    setButtons(packet.buttons)
  }

  /// Releases held buttons if the phone goes quiet, and prints the packet rate now and then.
  func startWatchdog(on queue: DispatchQueue) {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
    timer.setEventHandler { [weak self] in
      self?.tick()
    }
    timer.resume()
    self.timer = timer
    lastReport = Self.now()
  }

  private func tick() {
    let now = Self.now()
    if !quiet && now - lastPacketTime > 0.5 {
      quiet = true
      print("Phone went quiet")
      releaseButtons()
    }
    if now - lastReport >= 5 {
      if packetCount > 0 {
        print("\(Int((Double(packetCount) / (now - lastReport)).rounded())) packets/s")
      }
      packetCount = 0
      lastReport = now
    }
  }

  private func move(dx: Double, dy: Double, now: Double) {
    syncCursorIfIdle(now: now)
    lastMoveTime = now
    cursor = clamp(CGPoint(x: cursor.x + dx, y: cursor.y + dy), now: now)
    let held = Self.buttonSpecs.first { buttons & $0.bit != 0 }
    post(held?.drag ?? .mouseMoved, button: held?.button ?? .left, at: cursor) { event in
      event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
      event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
    }
  }

  /// One line per notch, like a mouse wheel. Events posted here skip the system's natural
  /// scrolling flip, so it's applied by hand to match a real mouse.
  private func scroll(_ notches: Int16) {
    let natural = UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
    let lines = Int32(natural ? -notches : notches)
    guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0) else {
      return
    }
    event.post(tap: .cghidEventTap)
  }

  private func setButtons(_ newButtons: UInt8) {
    let changed = newButtons ^ buttons
    guard changed != 0 else { return }
    syncCursorIfIdle(now: Self.now())
    for spec in Self.buttonSpecs where changed & spec.bit != 0 {
      let down = newButtons & spec.bit != 0
      if down {
        countClick(spec.bit)
      }
      let clicks = Int64(clickCount)
      post(down ? spec.down : spec.up, button: spec.button, at: cursor) { event in
        // Without the click state, apps don't see double-clicks.
        event.setIntegerValueField(.mouseEventClickState, value: clicks)
      }
    }
    buttons = newButtons
  }

  private func releaseButtons() {
    if buttons != 0 {
      setButtons(0)
    }
  }

  /// If the phone hasn't moved the cursor lately, something else (the trackpad) may have.
  private func syncCursorIfIdle(now: Double) {
    if now - lastMoveTime > 0.1 {
      cursor = CGEvent(source: nil)?.location ?? cursor
    }
  }

  private func countClick(_ bit: UInt8) {
    let now = Self.now()
    let near = hypot(cursor.x - lastDownPoint.x, cursor.y - lastDownPoint.y) < 5
    if bit == lastDownBit && near && now - lastDownTime < NSEvent.doubleClickInterval {
      clickCount += 1
    } else {
      clickCount = 1
    }
    lastDownTime = now
    lastDownPoint = cursor
    lastDownBit = bit
  }

  private func post(_ type: CGEventType, button: CGMouseButton, at point: CGPoint, configure: (CGEvent) -> Void) {
    guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
      return
    }
    configure(event)
    event.post(tap: .cghidEventTap)
  }

  /// Keeps the cursor on a display, picking the nearest one when it would leave them all.
  private func clamp(_ point: CGPoint, now: Double) -> CGPoint {
    if displays.isEmpty || now - displaysTime > 2 {
      displays = Self.displayBounds()
      displaysTime = now
    }
    if displays.isEmpty || displays.contains(where: { $0.contains(point) }) {
      return point
    }
    var best = point
    var bestDistance = Double.infinity
    for rect in displays {
      let clamped = CGPoint(
        x: min(max(point.x, rect.minX), rect.maxX - 1),
        y: min(max(point.y, rect.minY), rect.maxY - 1)
      )
      let distance = hypot(clamped.x - point.x, clamped.y - point.y)
      if distance < bestDistance {
        bestDistance = distance
        best = clamped
      }
    }
    return best
  }

  private static func displayBounds() -> [CGRect] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
  }

  private static func now() -> Double {
    ProcessInfo.processInfo.systemUptime
  }
}
