import Accelerate

/// Measures how much the desk image grows or shrinks from frame to frame, which tells how far the
/// camera moved toward or away from the desk. Lighting doesn't affect it, and neither does how
/// fine or coarse the texture is.
///
/// Lifting the phone makes the texture look smaller, which spreads its spectrum outward. On a
/// log-polar grid (log of spatial frequency down, angle across), a change of size becomes a plain
/// shift down the grid and a rotation a shift across it, so phase correlation finds them the same
/// way it finds the phone sliding (the Fourier-Mellin method). The spectrum's magnitude doesn't
/// depend on where the texture sits in the frame, so sliding doesn't upset it.
final class ScaleEstimator {
  static let rings = 64
  static let angles = 64
  /// Spatial frequencies used, in FFT bins of the tracker image. Lower ones carry mostly the
  /// window and the torch's glow, which don't change size with the texture; higher ones are
  /// mostly noise.
  static let minRadius = 3.0
  static let maxRadius = 50.0
  /// Weaker matches are ignored. Unrelated images peak at up to about 0.2; real ones at 0.7 or more.
  static let minPeak: Float = 0.25

  /// Natural log of the size change per ring of the grid.
  let logStep = log(maxRadius / minRadius) / Double(rings - 1)

  private let n: Int
  private let correlator = PhaseCorrelator(n: rings, wrapsX: true)
  private let power: UnsafeMutablePointer<Float>
  private let grid: UnsafeMutablePointer<Float>
  /// For each grid point, four spectrum bins and their bilinear weights.
  private let taps: [Int]
  private let weights: [Float]
  private var lastRelative = 0.0

  /// - Parameter n: size of the tracker image whose spectrum is passed to `step`.
  init(n: Int) {
    self.n = n
    let points = Self.rings * Self.angles
    power = UnsafeMutablePointer<Float>.allocate(capacity: n * n)
    power.initialize(repeating: 0, count: n * n)
    grid = UnsafeMutablePointer<Float>.allocate(capacity: points)
    grid.initialize(repeating: 0, count: points)

    var taps: [Int] = []
    var weights: [Float] = []
    taps.reserveCapacity(points * 4)
    weights.reserveCapacity(points * 4)
    for ring in 0..<Self.rings {
      let radius = Self.minRadius * exp(Double(ring) * logStep)
      for column in 0..<Self.angles {
        // Half a turn is enough: a real image's spectrum is symmetric through the center.
        let angle = Double.pi * Double(column) / Double(Self.angles)
        let x = radius * cos(angle)
        let y = radius * sin(angle)
        let x0 = Int(floor(x))
        let y0 = Int(floor(y))
        let fx = Float(x - Double(x0))
        let fy = Float(y - Double(y0))
        for (dx, dy, weight) in [(0, 0, (1 - fx) * (1 - fy)), (1, 0, fx * (1 - fy)), (0, 1, (1 - fx) * fy), (1, 1, fx * fy)] {
          let bx = ((x0 + dx) % n + n) % n
          let by = ((y0 + dy) % n + n) % n
          taps.append(by * n + bx)
          weights.append(weight)
        }
      }
    }
    self.taps = taps
    self.weights = weights
  }

  deinit {
    power.deallocate()
    grid.deallocate()
  }

  /// Change in the log of the camera's distance from the desk since the last call: positive when
  /// it moved away. Nil when the match is too weak to trust, including the first call.
  func step(_ spectrum: (real: UnsafePointer<Float>, imaginary: UnsafePointer<Float>)) -> Double? {
    let count = n * n
    var split = DSPSplitComplex(realp: UnsafeMutablePointer(mutating: spectrum.real), imagp: UnsafeMutablePointer(mutating: spectrum.imaginary))
    vDSP_zvmags(&split, 1, power, 1, vDSP_Length(count))
    // Magnitude, not log power: log gives faint, noisy parts of the spectrum as much say as the
    // texture itself, and on wood grain, where the texture fills a narrow band, that held small
    // size changes back by a third in testing.
    var length = Int32(count)
    vvsqrtf(power, power, &length)

    let points = Self.rings * Self.angles
    taps.withUnsafeBufferPointer { taps in
      weights.withUnsafeBufferPointer { weights in
        for point in 0..<points {
          let base = point * 4
          grid[point] = power[taps[base]] * weights[base]
            + power[taps[base + 1]] * weights[base + 1]
            + power[taps[base + 2]] * weights[base + 2]
            + power[taps[base + 3]] * weights[base + 3]
        }
      }
    }
    // Divide each ring by its average. What's left is the pattern around the rings, which moves
    // with the texture's size, and not the overall fall-off with frequency, which barely does.
    for ring in 0..<Self.rings {
      let row = grid + ring * Self.angles
      var mean: Float = 0
      vDSP_meanv(row, 1, &mean, vDSP_Length(Self.angles))
      var scale = 1 / max(mean, 1e-6)
      var negativeOne: Float = -1
      vDSP_vsmsa(row, 1, &scale, &negativeOne, row, 1, vDSP_Length(Self.angles))
    }

    guard let result = correlator.correlate(grid), result.peak >= Self.minPeak else {
      correlator.promoteCurrentToKey()
      lastRelative = 0
      return nil
    }
    // Spectrum moving out to higher frequencies (down the grid) means the texture shrank.
    let relative = Double(result.dy) * logStep
    let change = relative - lastRelative
    lastRelative = relative
    // A keyframe, like the tracker's, so noise doesn't add up while the height holds steady.
    // Replace it before the match gets weak or the shift large.
    if abs(relative) > 0.08 || result.peak < 2 * Self.minPeak {
      correlator.promoteCurrentToKey()
      lastRelative = 0
    }
    return change
  }
}
