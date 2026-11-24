import Foundation

/// Auto light: sets exposure, ISO and torch so the desk image stays at the brightness asked for,
/// with the torch as low as it can go.
///
/// The torch is what costs power and heat; exposure and ISO cost nothing. So when the image needs
/// more light, the exposure gets longer first, up to the longest that doesn't blur fast moves,
/// then the ISO goes up to its ceiling, and only then does the torch come up. When there's light
/// to spare, the torch goes down first. While the brightness is right, it keeps trading torch for
/// exposure and ISO as long as they have room, so room light takes over whenever there's enough.
///
/// Higher ISO means a noisier image. The ISO ceiling follows how well the tracker matches while
/// the phone is at rest, when only noise and flicker from room lights can spoil the match: if
/// that falls below the minimum, the ceiling comes down and the torch makes up the difference.
///
/// Call only from the camera's frame queue.
final class LightController {
  struct Config {
    /// Mean brightness to aim for, 0 to 255.
    var brightness: Double
    var maxExposureMicros: Double
    var maxISO: Double
    /// Lowest acceptable match strength with the phone at rest.
    var minRestPeak: Double
  }

  /// What it last asked the camera for. Nil while auto light is off.
  private(set) var light: CameraLight?
  /// The ISO it goes up to before turning the torch up, unless the torch is already full.
  private(set) var isoCeiling = 0.0

  /// A change shows up in frames about this much later, s. Frames before that have the old light.
  private static let settleTime = 0.06
  /// After settling, brightness is averaged over this long before the next change, s. Long
  /// enough to average out flicker from room lights, which can beat with the frame rate.
  private static let measureTime = 0.1
  /// Brightness within this factor of the target is close enough.
  private static let tolerance = log(1.12)
  /// Largest correction per step.
  private static let maxStep = 4.0
  /// While the brightness is right, swap this factor of torch for exposure and ISO per step.
  private static let tradeStep = 1.15
  /// Dimmest torch level used. Below this the torch is off.
  private static let minTorch = 0.02
  /// How often the ISO ceiling may move, s. The rest peak takes a while to show a change.
  private static let ceilingInterval = 0.5
  /// The rest peak must beat the minimum by this much before the ceiling goes back up.
  private static let ceilingMargin = 0.1
  /// The rest peak only says anything about noise once the brightness has been right this long, s.
  /// Too dark also spoils the match, and the rest peak is averaged, so it lags.
  private static let steadyTime = 0.5

  private var windowStart = 0.0
  private var brightnessSum = 0.0
  private var brightnessCount = 0
  private var lastCeilingChange = 0.0
  /// When the brightness last came within tolerance, nil while it's off.
  private var onTargetSince: Double?

  var isRunning: Bool { light != nil }

  /// Starts from `initial`, normally the manual settings. Returns the light to apply.
  func start(from initial: CameraLight, config: Config, limits: CameraInfo, time: Double) -> CameraLight {
    let bounds = Bounds(config: config, limits: limits)
    isoCeiling = bounds.maxISO
    let light = bounds.clamp(initial)
    self.light = light
    onTargetSince = nil
    restartWindow(at: time)
    return light
  }

  func stop() {
    light = nil
  }

  /// Feeds one frame. Returns a new light to apply, or nil to keep the current one.
  ///
  /// - Parameters:
  ///   - restPeak: the tracker's match strength with the phone at rest, nil if it hasn't been
  ///     at rest lately.
  ///   - paused: the image isn't of the desk right now, as when lifted: hold everything.
  func update(time: Double, brightness: Float, restPeak: Double?, paused: Bool, config: Config, limits: CameraInfo) -> CameraLight? {
    guard let current = light else { return nil }
    guard !paused else {
      onTargetSince = nil
      restartWindow(at: time)
      return nil
    }
    guard time - windowStart >= Self.settleTime else { return nil }
    brightnessSum += Double(brightness)
    brightnessCount += 1
    guard time - windowStart >= Self.settleTime + Self.measureTime, brightnessCount >= 3 else { return nil }
    let measured = max(brightnessSum / Double(brightnessCount), 1)

    let bounds = Bounds(config: config, limits: limits)
    let need = config.brightness / measured
    if abs(log(need)) > Self.tolerance {
      onTargetSince = nil
    } else if onTargetSince == nil {
      onTargetSince = time
    }
    updateCeiling(time: time, restPeak: restPeak, light: current, config: config, bounds: bounds)

    var next = current
    if log(need) > Self.tolerance {
      brighten(&next, by: min(need, Self.maxStep), bounds: bounds)
    } else if log(need) < -Self.tolerance {
      dim(&next, by: max(need, 1 / Self.maxStep), bounds: bounds)
    } else {
      trade(&next, bounds: bounds)
    }
    next = bounds.clamp(next)

    guard Self.differs(next, current) else {
      // Nothing changed, so nothing to wait for: measure again from the next frame.
      restartWindow(at: time - Self.settleTime)
      return nil
    }
    light = next
    restartWindow(at: time)
    return next
  }

  // MARK: - Steps

  private func brighten(_ light: inout CameraLight, by factor: Double, bounds: Bounds) {
    var left = raise(&light.exposureMicros, by: factor, to: bounds.maxExposure)
    left = raise(&light.iso, by: left, to: isoCeiling)
    guard left > 1.001 else { return }
    if light.torchLevel < bounds.maxTorch {
      // From off, start low: how much the torch adds depends on the surface.
      light.torchLevel = min(max(light.torchLevel * left, Self.minTorch * left), bounds.maxTorch)
    } else {
      // The torch is full, missing, or held back because the phone is hot. A noisier image
      // still tracks; a dark one doesn't.
      _ = raise(&light.iso, by: left, to: bounds.limits.maxISO)
    }
  }

  private func dim(_ light: inout CameraLight, by factor: Double, bounds: Bounds) {
    // ISO past the ceiling only made up for missing torch, so it goes first.
    var left = lower(&light.iso, by: factor, to: max(isoCeiling, bounds.limits.minISO))
    guard left < 0.999 else { return }
    if light.torchLevel > 0 {
      let torch = light.torchLevel * left
      light.torchLevel = torch < Self.minTorch ? 0 : torch
      // How much that dims depends on the room light, so measure before going further.
      return
    }
    left = lower(&light.iso, by: left, to: bounds.limits.minISO)
    _ = lower(&light.exposureMicros, by: left, to: bounds.limits.minExposureMicros)
  }

  /// With the brightness right, move toward the cheapest way to get it.
  private func trade(_ light: inout CameraLight, bounds: Bounds) {
    if light.iso > isoCeiling * 1.01 && light.torchLevel < bounds.maxTorch {
      // The ceiling came down, or the torch is available again: some torch instead of ISO.
      let factor = min(Self.tradeStep, light.iso / isoCeiling)
      light.iso /= factor
      light.torchLevel = min(max(light.torchLevel * factor, Self.minTorch), bounds.maxTorch)
      return
    }
    guard light.torchLevel > 0 else { return }
    var left = raise(&light.exposureMicros, by: Self.tradeStep, to: bounds.maxExposure)
    left = raise(&light.iso, by: left, to: isoCeiling)
    let gained = Self.tradeStep / left
    guard gained > 1.001 else { return }
    let torch = light.torchLevel / gained
    light.torchLevel = torch < Self.minTorch ? 0 : torch
  }

  private func updateCeiling(time: Double, restPeak: Double?, light: CameraLight, config: Config, bounds: Bounds) {
    isoCeiling = min(max(isoCeiling, bounds.limits.minISO), bounds.maxISO)
    guard
      let restPeak,
      let steady = onTargetSince, time - steady >= Self.steadyTime,
      time - lastCeilingChange >= Self.ceilingInterval
    else {
      return
    }
    let iso = light.iso
    if restPeak < config.minRestPeak && light.torchLevel < bounds.maxTorch {
      // Too noisy at rest: less ISO, more torch. From the ISO in use, so it bites at once. Not
      // with the torch already full: it can't make up the difference, and the ceiling would
      // only sink while nothing gets better.
      isoCeiling = max(min(isoCeiling, iso) / 1.3, bounds.limits.minISO)
      lastCeilingChange = time
    } else if restPeak > config.minRestPeak + Self.ceilingMargin && iso >= isoCeiling * 0.95 && isoCeiling < bounds.maxISO {
      // Clean at the ceiling: try a little more ISO.
      isoCeiling = min(isoCeiling * 1.15, bounds.maxISO)
      lastCeilingChange = time
    }
  }

  // MARK: - Helpers

  private struct Bounds {
    let limits: CameraInfo
    let maxExposure: Double
    let maxISO: Double
    let maxTorch: Double

    init(config: Config, limits: CameraInfo) {
      self.limits = limits
      maxExposure = max(min(config.maxExposureMicros, limits.maxExposureMicros), limits.minExposureMicros)
      maxISO = max(min(config.maxISO, limits.maxISO), limits.minISO)
      maxTorch = limits.hasTorch ? 1 : 0
    }

    func clamp(_ light: CameraLight) -> CameraLight {
      CameraLight(
        exposureMicros: min(max(light.exposureMicros, limits.minExposureMicros), maxExposure),
        iso: min(max(light.iso, limits.minISO), limits.maxISO),
        torchLevel: min(max(light.torchLevel, 0), maxTorch)
      )
    }
  }

  /// Multiplies `value` by up to `factor` without passing `cap`. Returns the part of the factor
  /// left over.
  private func raise(_ value: inout Double, by factor: Double, to cap: Double) -> Double {
    guard value < cap, factor > 1 else { return factor }
    let raised = min(value * factor, cap)
    let left = factor * value / raised
    value = raised
    return left
  }

  private func lower(_ value: inout Double, by factor: Double, to floor: Double) -> Double {
    guard value > floor, factor < 1 else { return factor }
    let lowered = max(value * factor, floor)
    let left = factor * value / lowered
    value = lowered
    return left
  }

  private func restartWindow(at time: Double) {
    windowStart = time
    brightnessSum = 0
    brightnessCount = 0
  }

  private static func differs(_ a: CameraLight, _ b: CameraLight) -> Bool {
    abs(log(a.exposureMicros / b.exposureMicros)) > 0.02
      || abs(log(a.iso / b.iso)) > 0.02
      || abs(a.torchLevel - b.torchLevel) > 0.004
  }
}
