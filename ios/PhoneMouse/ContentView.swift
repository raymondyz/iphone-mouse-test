import SwiftUI

enum Layout {
  static let iconSize: CGFloat = 40
  static let iconSpacing: CGFloat = 20
  static let iconsTop: CGFloat = 16
  static let iconCount: CGFloat = 3
  /// The settings, recenter and reset-height icons sit at the top of the strip between L and R,
  /// out of the palm's way; the scroll wheel fills the rest of it.
  static let wheelTop = iconsTop + iconSize * iconCount + iconSpacing * (iconCount - 1) + 8
}

struct ContentView: View {
  @StateObject private var model = AppModel()
  @State private var showSettings = false

  var body: some View {
    GeometryReader { geometry in
      let buttonFraction = CGFloat(model.settings.buttonAreaFraction)
      let buttonHeight = geometry.size.height * buttonFraction
      let wheelFraction = CGFloat(model.settings.wheelWidthFraction)
      let wheelWidth = geometry.size.width * wheelFraction

      ZStack(alignment: .top) {
        VStack(spacing: 0) {
          HStack(spacing: 0) {
            ButtonZone(label: "L", pressed: model.buttons.contains(.left))
            WheelZone(pressed: model.buttons.contains(.middle), scrolling: model.touchStats.scrolling)
              .padding(.top, Layout.wheelTop)
              .frame(width: wheelWidth)
            ButtonZone(label: "R", pressed: model.buttons.contains(.right))
          }
          .frame(height: buttonHeight)
          PalmArea(model: model)
        }

        TouchSurface(
          buttonAreaFraction: buttonFraction,
          wheelWidthFraction: wheelFraction,
          wheelTop: Layout.wheelTop,
          maxFingerRadius: CGFloat(model.settings.maxFingerRadius),
          showTouches: model.settings.showTouches,
          onButton: { button, down in model.setButton(button, down: down) },
          onScroll: { points in model.scroll(points) },
          onStats: { stats in model.updateTouchStats(stats) }
        )

        VStack(spacing: Layout.iconSpacing) {
          IconButton(systemName: "gearshape") { showSettings = true }
          IconButton(systemName: "scope") { model.resetTrail() }
          IconButton(systemName: "arrow.down.to.line") { model.resetHeight() }
        }
        .frame(width: wheelWidth)
        .padding(.top, Layout.iconsTop)
      }
    }
    .background(Color.black)
    .preferredColorScheme(.dark)
    .statusBarHidden()
    .persistentSystemOverlays(.hidden)
    .defersSystemGestures(on: .all)
    .sheet(isPresented: $showSettings) {
      SettingsView(model: model)
    }
    .onAppear {
      UIApplication.shared.isIdleTimerDisabled = true
      model.start()
    }
  }
}

private struct ButtonZone: View {
  let label: String
  let pressed: Bool

  var body: some View {
    RoundedRectangle(cornerRadius: 20)
      .fill(pressed ? Color.accentColor.opacity(0.6) : Color.white.opacity(0.08))
      .overlay(
        Text(label)
          .font(.system(size: 40, weight: .semibold, design: .rounded))
          .foregroundStyle(.white.opacity(0.5))
      )
      .padding(6)
  }
}

/// The strip between L and R: tap to middle-click, swipe to scroll.
private struct WheelZone: View {
  let pressed: Bool
  let scrolling: Bool

  var body: some View {
    RoundedRectangle(cornerRadius: 14)
      .fill(pressed ? Color.accentColor.opacity(0.6) : Color.white.opacity(scrolling ? 0.18 : 0.08))
      .overlay(
        // Ridges, so it reads as a wheel.
        VStack(spacing: 8) {
          ForEach(0..<7, id: \.self) { _ in
            Capsule()
              .fill(Color.white.opacity(0.3))
              .frame(width: 18, height: 2)
          }
        }
      )
      .padding(.vertical, 6)
  }
}

private struct IconButton: View {
  let systemName: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: systemName)
        .font(.system(size: 20))
        .foregroundStyle(.white.opacity(0.7))
        .frame(width: Layout.iconSize, height: Layout.iconSize)
        .contentShape(Rectangle())
    }
  }
}

private struct PalmArea: View {
  @ObservedObject var model: AppModel

  var body: some View {
    ZStack {
      TrailCanvas(trail: model.trail)
      if let message = model.snapshot.calibrationMessage {
        Text(message)
          .font(.system(size: 20, weight: .semibold))
          .multilineTextAlignment(.center)
          .foregroundStyle(.white)
          .padding(16)
          .background(Color.purple.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
          .padding(24)
      }
      VStack(alignment: .leading) {
        HStack(alignment: .top) {
          StatsPanel(model: model)
          Spacer(minLength: 8)
          if let preview = model.snapshot.preview {
            // Rotated so the preview matches the phone's orientation, as if looking through it.
            Image(decorative: preview, scale: 1)
              .interpolation(.none)
              .resizable()
              .frame(width: 128, height: 128)
              .rotationEffect(.degrees(90))
              .overlay(Rectangle().stroke(Color.white.opacity(0.3)))
          }
        }
        Spacer()
      }
      .padding(12)
    }
  }
}

private struct TrailCanvas: View {
  let trail: [CGPoint]

  var body: some View {
    Canvas { context, size in
      let center = CGPoint(x: size.width / 2, y: size.height / 2)
      var cross = Path()
      cross.move(to: CGPoint(x: center.x - 12, y: center.y))
      cross.addLine(to: CGPoint(x: center.x + 12, y: center.y))
      cross.move(to: CGPoint(x: center.x, y: center.y - 12))
      cross.addLine(to: CGPoint(x: center.x, y: center.y + 12))
      context.stroke(cross, with: .color(.white.opacity(0.25)), lineWidth: 1)

      guard let last = trail.last else { return }
      var path = Path()
      path.addLines(trail.map { CGPoint(x: center.x + $0.x, y: center.y + $0.y) })
      context.stroke(path, with: .color(.green.opacity(0.6)), lineWidth: 2)
      let dot = CGPoint(x: center.x + last.x, y: center.y + last.y)
      context.fill(Path(ellipseIn: CGRect(x: dot.x - 8, y: dot.y - 8, width: 16, height: 16)), with: .color(.green))
    }
  }
}

private struct StatsPanel: View {
  @ObservedObject var model: AppModel

  var body: some View {
    let snapshot = model.snapshot
    let info = model.cameraInfo
    let touches = model.touchStats
    VStack(alignment: .leading, spacing: 3) {
      Text(snapshot.state.rawValue.uppercased())
        .font(.system(size: 15, weight: .bold, design: .monospaced))
        .foregroundStyle(color(for: snapshot.state))
      line("\(Int(snapshot.fps.rounded())) fps  \(snapshot.dropped) dropped  \(format(snapshot.processMillis)) ms")
      line("peak \(format(Double(snapshot.peak)))  rest \(snapshot.restPeak.map { format($0) } ?? "–")  cutoff \(format(model.settings.confidenceThreshold))")
      line("\(snapshot.autoLight ? "auto " : "")torch \(format(snapshot.light.torchLevel)) iso \(Int(snapshot.light.iso.rounded())) \(Int(snapshot.light.exposureMicros.rounded()))µs")
      line("light \(Int(snapshot.brightness))  sharp \(format(Double(snapshot.sharpness), 3)) / \(format(Double(snapshot.referenceSharpness), 3))")
      line("match \(format(Double(snapshot.focusMatch))) / \(format(Double(snapshot.referenceMatch)))\(snapshot.referenceMatch < LiftDetector.minFocusMatch ? "  lands by height" : "")")
      line("height \(format(snapshot.height, 1))/\(format(model.settings.liftMillimeters, 1))  imu \(format(snapshot.imuHeight, 1))  cam \(snapshot.cameraHeight.map { format($0, 1) } ?? "–") mm")
      line("lens \(format(Double(snapshot.lensPosition)))  \(thermalLabel(snapshot.thermal))")
      line("touches \(touches.active)  palm \(touches.ignored)  cancelled \(touches.cancelled)")
      line("finger \(Int(touches.lastFingerRadius.rounded())) / \(Int(model.settings.maxFingerRadius.rounded())) pt")
      line("imu \(Int(snapshot.sensorRate.rounded())) Hz  \(format(snapshot.millimetersPerPixel, 3)) mm/px  agree \(format(snapshot.sensorAgreement))")
      line("\(info.name) \(info.width)×\(info.height) @ \(Int(info.fps.rounded()))")
      line(snapshot.linkStatus)
      if let error = model.errorMessage {
        Text(error)
          .font(.system(size: 12))
          .foregroundStyle(.red)
      }
    }
    .frame(maxWidth: 230, alignment: .leading)
  }

  private func line(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 12, design: .monospaced))
      .foregroundStyle(.white.opacity(0.8))
      .lineLimit(2)
  }

  private func format(_ value: Double, _ digits: Int = 2) -> String {
    String(format: "%.\(digits)f", value)
  }

  private func color(for state: TrackState) -> Color {
    switch state {
    case .tracking: return .green
    case .frozen: return .blue
    case .lifted: return .yellow
    case .lost: return .red
    case .idle: return .gray
    case .inertial: return .purple
    case .held: return .teal
    }
  }

  private func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: return "cool"
    case .fair: return "warm"
    case .serious: return "HOT"
    case .critical: return "CRITICAL"
    @unknown default: return "?"
    }
  }
}
