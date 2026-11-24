import Accelerate

/// Phase correlation between n×n grayscale images, where n is a power of two.
///
/// Holds the spectrum of one keyframe and measures how far each new image has shifted from it.
/// Measuring against a keyframe, not the previous frame, keeps per-frame noise from adding up
/// into drift while the phone sits still.
///
/// The cross-power spectrum is weighted by a Gaussian, which turns the correlation peak into a
/// Gaussian blob. A log-parabola fit then finds its center without the pull toward whole pixels
/// that a plain parabola fit has, and the weighting also discards the noisiest high frequencies.
/// On synthetic texture this cut subpixel error from about 0.2 px to under 0.05 px.
final class PhaseCorrelator {
  struct Result {
    /// Shift of the current image relative to the keyframe, in pixels.
    var dx: Float
    var dy: Float
    /// Height of the correlation peak, 0 to 1. Unrelated images stay under about 0.1;
    /// real matches score 0.4 or more even with heavy sensor noise.
    var peak: Float
  }

  let n: Int
  private(set) var hasKey = false

  private let count: Int
  private let log2n: vDSP_Length
  private let setup: FFTSetup
  private let window: UnsafeMutablePointer<Float>
  private let centered: UnsafeMutablePointer<Float>
  private let curRe: UnsafeMutablePointer<Float>
  private let curIm: UnsafeMutablePointer<Float>
  private let keyRe: UnsafeMutablePointer<Float>
  private let keyIm: UnsafeMutablePointer<Float>
  private let prodRe: UnsafeMutablePointer<Float>
  private let prodIm: UnsafeMutablePointer<Float>
  private let magnitude: UnsafeMutablePointer<Float>
  private let weight: UnsafeMutablePointer<Float>
  private let weightSum: Float
  private let sigma: Float

  /// - Parameters:
  ///   - sigma: width of the correlation peak in pixels. 1.0 tested best: narrower brings back
  ///     the pull toward whole pixels, wider lets unrelated images score higher.
  ///   - wrapsX: the image wraps around left to right, like an angle axis, so it gets no window
  ///     across that way.
  init(n: Int, sigma: Float = 1.0, wrapsX: Bool = false) {
    precondition(n >= 8 && n & (n - 1) == 0, "n must be a power of two")
    let count = n * n
    let log2n = vDSP_Length(n.trailingZeroBitCount)
    guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
      fatalError("vDSP FFT setup failed")
    }

    // 2D Hann window so the image edges don't show up as a strong false match at zero shift.
    let hann = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
    let window = PhaseCorrelator.buffer(count)
    for y in 0..<n {
      for x in 0..<n {
        window[y * n + x] = hann[y] * (wrapsX ? 1 : hann[x])
      }
    }

    // Fourier transform of a Gaussian with the given sigma, laid out in FFT bin order.
    // The DC bin is zeroed: it carries brightness, not position.
    let weight = PhaseCorrelator.buffer(count)
    var weightSum: Float = 0
    for ky in 0..<n {
      for kx in 0..<n {
        let fx = Float(kx <= n / 2 ? kx : kx - n) / Float(n)
        let fy = Float(ky <= n / 2 ? ky : ky - n) / Float(n)
        let value = exp(-2 * Float.pi * Float.pi * sigma * sigma * (fx * fx + fy * fy))
        weight[ky * n + kx] = value
        weightSum += value
      }
    }
    weightSum -= weight[0]
    weight[0] = 0

    self.weight = weight
    self.weightSum = weightSum
    self.sigma = sigma
    self.n = n
    self.count = count
    self.log2n = log2n
    self.setup = setup
    self.window = window
    centered = PhaseCorrelator.buffer(count)
    curRe = PhaseCorrelator.buffer(count)
    curIm = PhaseCorrelator.buffer(count)
    keyRe = PhaseCorrelator.buffer(count)
    keyIm = PhaseCorrelator.buffer(count)
    prodRe = PhaseCorrelator.buffer(count)
    prodIm = PhaseCorrelator.buffer(count)
    magnitude = PhaseCorrelator.buffer(count)
  }

  deinit {
    vDSP_destroy_fftsetup(setup)
    for pointer in [window, centered, curRe, curIm, keyRe, keyIm, prodRe, prodIm, magnitude, weight] {
      pointer.deallocate()
    }
  }

  /// Takes the spectrum of `image` and compares it with the keyframe.
  /// Returns nil when there is no keyframe yet. The spectrum is kept, so `promoteCurrentToKey()`
  /// can make this image the new keyframe without another FFT.
  func correlate(_ image: UnsafePointer<Float>) -> Result? {
    computeSpectrum(image)
    guard hasKey else { return nil }

    let length = vDSP_Length(count)
    var key = DSPSplitComplex(realp: keyRe, imagp: keyIm)
    var cur = DSPSplitComplex(realp: curRe, imagp: curIm)
    var prod = DSPSplitComplex(realp: prodRe, imagp: prodIm)

    // Cross-power spectrum: conj(key) × current, normalized to unit magnitude, then weighted.
    vDSP_zvmul(&key, 1, &cur, 1, &prod, 1, length, -1)
    vDSP_zvabs(&prod, 1, magnitude, 1, length)
    var epsilon: Float = 1e-12
    vDSP_vsadd(magnitude, 1, &epsilon, magnitude, 1, length)
    vDSP_vdiv(magnitude, 1, prodRe, 1, prodRe, 1, length)
    vDSP_vdiv(magnitude, 1, prodIm, 1, prodIm, 1, length)
    vDSP_vmul(prodRe, 1, weight, 1, prodRe, 1, length)
    vDSP_vmul(prodIm, 1, weight, 1, prodIm, 1, length)

    // Back to the spatial domain: a Gaussian blob sits at the shift.
    vDSP_fft2d_zip(setup, &prod, 1, 0, log2n, log2n, FFTDirection(kFFTDirection_Inverse))

    var maxValue: Float = 0
    var maxIndex: vDSP_Length = 0
    vDSP_maxvi(prodRe, 1, &maxValue, &maxIndex, length)
    let px = Int(maxIndex) % n
    let py = Int(maxIndex) / n

    let sx = subpixel(value(px - 1, py), value(px, py), value(px + 1, py))
    let sy = subpixel(value(px, py - 1), value(px, py), value(px, py + 1))
    var dx = Float(px) + sx
    var dy = Float(py) + sy
    if dx > Float(n / 2) { dx -= Float(n) }
    if dy > Float(n / 2) { dy -= Float(n) }

    // A perfect whole-pixel match sums every weight at the peak.
    return Result(dx: dx, dy: dy, peak: maxValue / weightSum)
  }

  /// The peak's height as if the shift were a whole number of pixels. The peak is a Gaussian
  /// blob, so a shift that falls between pixels reads up to a fifth lower at its highest sample.
  func wholePixelPeak(_ result: Result) -> Float {
    let fx = result.dx - result.dx.rounded()
    let fy = result.dy - result.dy.rounded()
    return min(result.peak * exp((fx * fx + fy * fy) / (2 * sigma * sigma)), 1)
  }

  /// Spectrum of the image from the last `correlate` call, windowed, in FFT bin order (row-major,
  /// rows are vertical frequency). Valid until the next call.
  var currentSpectrum: (real: UnsafePointer<Float>, imaginary: UnsafePointer<Float>) {
    (UnsafePointer(curRe), UnsafePointer(curIm))
  }

  /// Makes the image from the last `correlate` call the keyframe.
  func promoteCurrentToKey() {
    keyRe.update(from: curRe, count: count)
    keyIm.update(from: curIm, count: count)
    hasKey = true
  }

  private func computeSpectrum(_ image: UnsafePointer<Float>) {
    let length = vDSP_Length(count)
    var mean: Float = 0
    vDSP_meanv(image, 1, &mean, length)
    var negativeMean = -mean
    vDSP_vsadd(image, 1, &negativeMean, centered, 1, length)
    vDSP_vmul(centered, 1, window, 1, curRe, 1, length)
    vDSP_vclr(curIm, 1, length)
    var split = DSPSplitComplex(realp: curRe, imagp: curIm)
    vDSP_fft2d_zip(setup, &split, 1, 0, log2n, log2n, FFTDirection(kFFTDirection_Forward))
  }

  /// Correlation surface value with wrap-around indexing.
  private func value(_ x: Int, _ y: Int) -> Float {
    prodRe[((y + n) % n) * n + (x + n) % n]
  }

  /// Center of the Gaussian through three neighboring samples, as an offset from the middle one.
  /// A parabola through the logs of the samples is exact for a Gaussian peak.
  private func subpixel(_ left: Float, _ center: Float, _ right: Float) -> Float {
    guard left > 0, center > 0, right > 0 else { return 0 }
    let l = log(left)
    let c = log(center)
    let r = log(right)
    let denominator = l - 2 * c + r
    guard denominator < -1e-9 else { return 0 }
    return max(-0.5, min(0.5, 0.5 * (l - r) / denominator))
  }

  private static func buffer(_ count: Int) -> UnsafeMutablePointer<Float> {
    let pointer = UnsafeMutablePointer<Float>.allocate(capacity: count)
    pointer.initialize(repeating: 0, count: count)
    return pointer
  }
}
