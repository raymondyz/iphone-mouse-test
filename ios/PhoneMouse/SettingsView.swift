import SwiftUI

struct SettingsView: View {
  @ObservedObject var model: AppModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Mac IP address", text: $model.settings.host)
            .keyboardType(.numbersAndPunctuation)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          TextField("Port", value: $model.settings.port, format: .number.grouping(.never))
            .keyboardType(.numberPad)
          Text(model.snapshot.linkStatus)
            .font(.footnote)
            .foregroundStyle(.secondary)
        } header: {
          Text("Mac")
        } footer: {
          Text("The receiver prints the Mac's addresses when it starts.")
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
          Toggle("Manual focus", isOn: $model.settings.manualFocus)
          if model.settings.manualFocus {
            SliderRow(title: "Lens position", value: $model.settings.lensPosition, range: 0...1) { String(format: "%.3f", $0) }
          } else {
            Button("Refocus") { model.engine.refocus() }
          }
          Button("Lock focus where it is now") { model.useCurrentLensPosition() }
        }

        Section {
          SliderRow(title: "Button area", value: $model.settings.buttonAreaFraction, range: 0.25...0.7) { "top \(Int(($0 * 100).rounded()))%" }
          SliderRow(title: "Max finger size", value: $model.settings.maxFingerRadius, range: 15...100) { "\(Int($0.rounded())) pt" }
          Toggle("Show touches", isOn: $model.settings.showTouches)
        } header: {
          Text("Buttons")
        } footer: {
          Text("Only fingertip-sized touches that start in the button area click. Anything below it, and any contact bigger than the max finger size, is ignored as palm. Show touches circles each touch: green clicks, gray is ignored, red was too big.")
        }

        Section {
          SliderRow(title: "Region of frame", value: $model.settings.regionFraction, range: 0.3...1) { String(format: "%.2f", $0) }
          SliderRow(title: "Confidence cutoff", value: $model.settings.confidenceThreshold, range: 0.05...0.5) { String(format: "%.3f", $0) }
          SliderRow(title: "Deadband", value: $model.settings.deadband, range: 0...0.5) { String(format: "%.2f px", $0) }
          SliderRow(title: "Freeze after tap", value: $model.settings.freezeMillis, range: 0...100) { "\(Int($0.rounded())) ms" }
        } header: {
          Text("Tracking")
        } footer: {
          Text("Set the cutoff above the peak you see when the phone is lifted or over a blank surface.")
        }

        Section {
          SliderRow(title: "Lift: brightness ratio", value: $model.settings.liftBrightnessRatio, range: 0.2...0.95) { String(format: "%.2f", $0) }
          SliderRow(title: "Lift: sharpness ratio", value: $model.settings.liftSharpnessRatio, range: 0.2...0.95) { String(format: "%.2f", $0) }
          Button("Recalibrate on-desk baseline") { model.engine.recalibrate() }
        } header: {
          Text("Lift")
        } footer: {
          Text("The phone counts as lifted when light or sharpness falls below this share of its on-desk value. Recalibrate with the phone resting on the desk.")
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
          Text("If the dot moves the wrong way when you slide the phone, fix it here.")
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
