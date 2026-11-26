import SwiftUI

struct SettingsView: View {
  @ObservedObject var model: AppModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Picker("Connection", selection: $model.settings.transport) {
            ForEach(Transport.allCases) { transport in
              Text(transport.label).tag(transport)
            }
          }
          switch model.settings.transport {
          case .bluetooth:
            SliderRow(title: "Report interval", value: $model.settings.reportIntervalMillis, range: 4...20) { "\(Int($0.rounded())) ms" }
          case .wifi:
            TextField("Mac IP address", text: $model.settings.host)
              .keyboardType(.numbersAndPunctuation)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
            TextField("Port", value: $model.settings.port, format: .number.grouping(.never))
              .keyboardType(.numberPad)
          }
          Text(model.snapshot.linkStatus)
            .font(.footnote)
            .foregroundStyle(.secondary)
        } header: {
          Text("Connection")
        } footer: {
          switch model.settings.transport {
          case .bluetooth:
            Text("Most computers: open their Bluetooth settings, connect to \(BluetoothMouse.name), and accept the pairing request on the phone. A Mac on the same Apple ID as this phone won't list it; use Find Mac below. Nothing needs to run on the computer.")
          case .wifi:
            Text("Run the receiver in mac/ on the Mac. It prints the addresses to enter here.")
          }
        }

        if model.settings.transport == .bluetooth {
          Section {
            HStack {
              Text(model.hostLink.name ?? "No Mac chosen")
              Spacer()
              Text(hostLinkLabel)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
            }
            if model.hostLink.name != nil {
              Button("Forget this Mac", role: .destructive) { model.engine.forgetHost() }
            }
            Button(model.hostLink.scanning ? "Scanning…" : "Find Mac") { model.engine.findHosts() }
              .disabled(model.hostLink.scanning)
            ForEach(model.hosts) { host in
              Button {
                model.engine.connectHost(host.id)
              } label: {
                HStack {
                  Text(host.name)
                    .foregroundStyle(.primary)
                  Spacer()
                  Text(host.rssi == 0 ? "already linked" : "\(host.rssi) dBm")
                    .foregroundStyle(.secondary)
                }
              }
            }
          } header: {
            Text("Mac on the same Apple ID")
          } footer: {
            Text("A Mac signed in to the same Apple ID as this phone is already paired with it through iCloud, so it never lists \(BluetoothMouse.name) in its Bluetooth settings. Connect from here instead: tap Find Mac, then tap your Mac. The nearest devices are at the top. The phone reconnects to it every time the app opens.")
          }
        }

        Section("Camera") {
          Picker("Camera", selection: $model.settings.camera) {
            ForEach(CameraChoice.allCases) { choice in
              Text(choice.label).tag(choice)
            }
          }
          Text(cameraSummary)
            .font(.footnote)
            .foregroundStyle(.secondary)
          Toggle("Manual focus", isOn: $model.settings.manualFocus)
          if model.settings.manualFocus {
            SliderRow(title: "Lens position", value: $model.settings.lensPosition, range: 0...1) { String(format: "%.3f", $0) }
          } else {
            Button("Refocus") { model.engine.refocus() }
          }
          Button("Lock focus where it is now") { model.useCurrentLensPosition() }
        }

        Section {
          Toggle("Auto light", isOn: $model.settings.autoLight)
          if model.settings.autoLight {
            Text(lightSummary)
              .font(.footnote.monospacedDigit())
              .foregroundStyle(.secondary)
            SliderRow(title: "Target brightness", value: $model.settings.autoBrightness, range: 30...200) { "\(Int($0.rounded())) / 255" }
            SliderRow(
              title: "Max exposure",
              value: $model.settings.autoMaxExposureMicros,
              range: exposureRange,
              logScale: true
            ) { "\(Int($0.rounded())) µs" }
            SliderRow(
              title: "Max ISO",
              value: $model.settings.autoMaxISO,
              range: isoRange,
              logScale: true
            ) { "\(Int($0.rounded()))" }
            SliderRow(title: "Min peak at rest", value: $model.settings.autoMinRestPeak, range: 0.3...0.95) { String(format: "%.2f", $0) }
          } else {
            SliderRow(
              title: "Exposure",
              value: $model.settings.exposureMicros,
              range: exposureRange,
              logScale: true
            ) { "\(Int($0.rounded())) µs" }
            SliderRow(
              title: "ISO",
              value: $model.settings.iso,
              range: isoRange,
              logScale: true
            ) { "\(Int($0.rounded()))" }
            SliderRow(title: "Torch", value: $model.settings.torchLevel, range: 0...1) { String(format: "%.2f", $0) }
          }
        } header: {
          Text("Light")
        } footer: {
          Text("The torch is most of the camera's power draw and heat. Auto light keeps the image at the target brightness with as little torch as it can: it lengthens the exposure up to Max exposure and raises the ISO up to Max ISO before it turns the torch up, and turns the torch down first when there's light to spare. Higher ISO is noisier, so if the tracker's match with the phone at rest (the readout's rest value) drops below Min peak at rest, it swaps some ISO for torch. Raise Min peak at rest if tracking gets worse with auto light on; lower Max exposure if fast moves blur. Auto light starts from the manual settings and leaves them as they were.")
        }

        Section {
          SliderRow(title: "Button area", value: $model.settings.buttonAreaFraction, range: 0.25...0.7) { "top \(Int(($0 * 100).rounded()))%" }
          SliderRow(title: "Max finger size", value: $model.settings.maxFingerRadius, range: 15...100) { "\(Int($0.rounded())) pt" }
          Toggle("Show touches", isOn: $model.settings.showTouches)
          Toggle("Move while clicking", isOn: $model.settings.moveWhileClicking)
          Group {
            SliderRow(title: "Click hold", value: $model.settings.clickHoldPixels, range: 0...10) { $0 < 0.05 ? "off" : String(format: "%.1f px", $0) }
            SliderRow(title: "Hold after click", value: $model.settings.clickHoldMillis, range: 100...2000, logScale: true) { "\(Int($0.rounded())) ms" }
          }
          .disabled(model.settings.moveWhileClicking)
        } header: {
          Text("Buttons")
        } footer: {
          Text("Only fingertip-sized touches that start in the button area click. Anything below it, and any contact bigger than the max finger size, is ignored as palm. Show touches circles each touch: green clicks, blue scrolls, gray is ignored, red was too big.\n\nTapping nudges the phone, which can move the cursor between the clicks of a double-click and spoil it. After a press, the cursor holds still until the phone moves more than Click hold, in tracker pixels (about 0.15 mm each), and after a click it keeps holding for Hold after click. Set that to the Mac's double-click speed (500 ms by default). Raise Click hold if double-clicks still fail; lower it if the cursor feels sticky after clicking.\n\nMove while clicking keeps the cursor moving through presses and releases, for games or drawing: no click hold, and no Freeze after touch for the buttons. The tap's nudge then reaches the cursor, so double-clicks need a steadier tap.")
        }

        Section {
          SliderRow(title: "Wheel width", value: $model.settings.wheelWidthFraction, range: 0.1...0.3) { "\(Int(($0 * 100).rounded()))% of screen" }
          SliderRow(title: "Swipe per notch", value: $model.settings.scrollPointsPerNotch, range: 3...40, logScale: true) { "\(Int($0.rounded())) pt" }
          Toggle("Invert scroll", isOn: $model.settings.invertScroll)
        } header: {
          Text("Scroll wheel")
        } footer: {
          Text("The strip between L and R is the wheel: tap it to middle-click, swipe along it to scroll. A shorter swipe per notch scrolls faster. The cursor holds still while you scroll. As a Bluetooth mouse, the Mac's own Scrolling speed and Natural scrolling settings apply too (System Settings › Mouse).")
        }

        Section {
          SliderRow(title: "Region of frame", value: $model.settings.regionFraction, range: 0.3...1) { String(format: "%.2f", $0) }
          SliderRow(title: "Confidence cutoff", value: $model.settings.confidenceThreshold, range: 0.05...0.5) { String(format: "%.3f", $0) }
          SliderRow(title: "Deadband", value: $model.settings.deadband, range: 0...0.5) { String(format: "%.2f px", $0) }
          SliderRow(title: "Freeze after touch", value: $model.settings.freezeMillis, range: 0...100) { "\(Int($0.rounded())) ms" }
        } header: {
          Text("Tracking")
        } footer: {
          Text("Set the cutoff above the peak you see when the phone is lifted or over a blank surface.")
        }

        Section {
          SliderRow(title: "Lift-off distance", value: $model.settings.liftMillimeters, range: 0.5...6) { String(format: "%.1f mm", $0) }
          SliderRow(title: "Landing sharpness", value: $model.settings.landingSharpness, range: 0.3...0.95) { "\(Int(($0 * 100).rounded()))% of pre-lift" }
          SliderRow(title: "Lens height", value: $model.settings.lensHeightMillimeters, range: 8...30) { "\(Int($0.rounded())) mm" }
        } header: {
          Text("Lift")
        } footer: {
          Text("The phone counts as lifted once the camera rises past the lift-off distance, measured by how much the desk texture shrinks and by the motion sensors, so room light doesn't matter. It's down again once it's back under half that and the image is about as sharp as just before the lift. Sharpness counts only fine detail that's still there in the next frame, so noise and the blurred view from up high don't count. Lens height is the lens's distance from the desk with the phone resting; it sets the camera's mm scale, so adjust it if the readout's cam height runs higher or lower than imu on quick lifts.")
        }

        Section {
          Picker("Motion source", selection: $model.settings.motionSource) {
            ForEach(MotionSource.allCases) { source in
              Text(source.label).tag(source)
            }
          }
          Toggle("Rotation compensation", isOn: $model.settings.rotationCompensation)
            .disabled(!model.settings.rotationCalibrated)
          Button(model.settings.rotationCalibrated ? "Recalibrate rotation" : "Calibrate rotation") {
            dismiss()
            model.engine.startRotationCalibration()
          }
          HStack {
            Text("Learned scale")
            Spacer()
            Text(scaleSummary)
              .foregroundStyle(.secondary)
          }
          Button("Reset learned scale") { model.engine.resetSensorScale() }
        } header: {
          Text("Motion sensors")
        } footer: {
          Text("The accelerometer takes over when the camera loses track (the state shows INERTIAL), and can track alone on glass and other surfaces the camera can't see. It's coarse: it senses starts and stops, not slow, steady motion, so fine pointing still needs the camera. The scale between the two is learned from your normal camera-tracked moves. Rotation compensation uses the gyro to stop the cursor drifting when you turn the phone. To calibrate it, keep your palm still and twist the phone back and forth for 3 seconds.")
        }

        Section {
          SliderRow(title: "Gain", value: $model.settings.gain, range: 0.25...20, logScale: true) { String(format: "%.2f", $0) }
          SliderRow(title: "Acceleration", value: $model.settings.acceleration, range: 0...2) { String(format: "%.2f", $0) }
          Toggle("Swap axes", isOn: $model.settings.swapAxes)
          Toggle("Invert X", isOn: $model.settings.invertX)
          Toggle("Invert Y", isOn: $model.settings.invertY)
        } header: {
          Text("Cursor")
        } footer: {
          Text("If the dot moves the wrong way when you slide the phone, fix it here. Acceleration only applies over Wi-Fi: as a Bluetooth mouse, the Mac applies its own (System Settings › Mouse › Tracking speed).")
        }

        Section("Display") {
          Toggle("Show tracker view", isOn: $model.settings.showTrackerView)
          Button("Reset dot") { model.resetTrail() }
        }

        Section {
          Button("Reset all settings", role: .destructive) {
            let host = model.settings.host
            var fresh = Settings()
            fresh.host = host
            model.settings = fresh
          }
        }
      }
      .navigationTitle("Settings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
  }

  private var scaleSummary: String {
    let snapshot = model.snapshot
    let strokes = snapshot.learnedStrokes == 1 ? "1 stroke" : "\(snapshot.learnedStrokes) strokes"
    return String(format: "%.3f mm/px, ", snapshot.millimetersPerPixel) + strokes
  }

  private var hostLinkLabel: String {
    switch model.hostLink.state {
    case .none: return model.hostLink.name == nil ? "" : "Not connected"
    case .connecting: return "Connecting…"
    case .connected: return "Linked"
    case .failed(let message): return message
    }
  }

  private var cameraSummary: String {
    let info = model.cameraInfo
    var parts = ["\(info.name), \(info.width)×\(info.height) at \(Int(info.fps.rounded())) fps"]
    if info.minFocusMillimeters > 0 {
      parts.append("focuses from \(info.minFocusMillimeters) mm")
    }
    if !info.hasTorch {
      parts.append("no torch")
    }
    return parts.joined(separator: ", ")
  }

  private var lightSummary: String {
    let snapshot = model.snapshot
    let light = snapshot.light
    let rest = snapshot.restPeak.map { String(format: "%.2f", $0) } ?? "–"
    return "Now: torch \(String(format: "%.2f", light.torchLevel)), ISO \(Int(light.iso.rounded())), \(Int(light.exposureMicros.rounded())) µs, brightness \(Int(snapshot.brightness)), rest peak \(rest)"
  }

  private var exposureRange: ClosedRange<Double> {
    let info = model.cameraInfo
    let low = max(info.minExposureMicros, 5)
    let high = max(info.maxExposureMicros, low * 2)
    return low...high
  }

  private var isoRange: ClosedRange<Double> {
    let info = model.cameraInfo
    let low = max(info.minISO, 1)
    let high = max(info.maxISO, low * 2)
    return low...high
  }
}

private struct SliderRow: View {
  let title: String
  @Binding var value: Double
  let range: ClosedRange<Double>
  var logScale = false
  let format: (Double) -> String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(title)
        Spacer()
        Text(format(value))
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      if logScale {
        Slider(
          value: Binding(
            get: { Foundation.log(min(max(value, range.lowerBound), range.upperBound)) },
            set: { value = Foundation.exp($0) }
          ),
          in: Foundation.log(range.lowerBound)...Foundation.log(range.upperBound)
        )
      } else {
        Slider(value: $value, in: range)
      }
    }
  }
}
