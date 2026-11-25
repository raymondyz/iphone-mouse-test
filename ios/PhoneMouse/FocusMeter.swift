import Accelerate

/// How sharp the desk looks, for telling when the phone is back down: the fine detail in the
/// full-resolution patch that is still there in the next frame.
///
/// The lens is focused for the desk, so lifting the phone blurs the fine detail away. Counting
/// neighbor differences can't tell that apart from two things a lift doesn't blur: sensor noise,
/// which grows with ISO, and the big shapes a lifted camera still sees under room light. So this
/// keeps only a band of fine detail, which leaves out the big shapes, and only the part of it that
/// matches the last frame where the tracker says it moved to, which leaves out the noise. It
/// weights by energy rather than whitening as the tracker's phase correlation does, so textures
/// whose detail sits in a narrow band, like wood grain, still score high.
///
/// In simulation, with the phone 30 cm up under room light, neighbor differences read 0.5 to 1.1
/// of their value on the desk; `detail` read under 0.4 of it wherever `match` on the desk was
/// 0.3 or more.
final class FocusMeter {
  struct Reading {
    /// RMS of the band's detail this image shares with the last one, over mean brightness.
    var detail: Float
    /// The shared detail's share of the band's energy, 0 to 1. Low when noise swamps the detail,
    /// and then `detail` says little about focus.
    var match: Float
  }

  let n: Int

  private let count: Int
  private let log2n: vDSP_Length
  private let setup: FFTSetup
  private let window: UnsafeMutablePointer<Float>
  private let weight: UnsafeMutablePointer<Float>
  /// Sum of the window's squares, for turning band energy back into RMS per pixel.
  private let windowEnergy: Float
  private var currentRe: UnsafeMutablePointer<Float>
  private var currentIm: UnsafeMutablePointer<Float>
  private var previousRe: UnsafeMutablePointer<Float>
  private var previousIm: UnsafeMutablePointer<Float>
  private let productRe: UnsafeMutablePointer<Float>
  private let productIm: UnsafeMutablePointer<Float>
  private let power: UnsafeMutablePointer<Float>
  private var previousEnergy: Float = 0
  private var hasPrevious = false

  /// - Parameters:
  ///   - sigma: the band's top, as a Gaussian blur in pixels. Finer detail is mostly noise.
  ///   - lowCutoff: the band's bottom, in cycles per pixel. Coarser shapes survive a lift's blur.
  ///     The cutoff is steep: big shapes have so much energy that a gentle one lets them through.
  init(n: Int, sigma: Float = 0.7, lowCutoff: Float = 0.06) {
    precondition(n >= 8 && n & (n - 1) == 0, "n must be a power of two")
    self.n = n
    count = n * n
    log2n = vDSP_Length(n.trailingZeroBitCount)
    guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
      fatalError("vDSP FFT setup failed")
    }
    self.setup = setup

    let hann = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
    window = FocusMeter.buffer(n * n)
    var windowEnergy: Float = 0
    for y in 0..<n {
      for x in 0..<n {
        let value = hann[y] * hann[x]
        window[y * n + x] = value
        windowEnergy += value * value
      }
    }
    self.windowEnergy = windowEnergy

    weight = FocusMeter.buffer(n * n)
    for ky in 0..<n {
      for kx in 0..<n {
        let fx = Float(kx <= n / 2 ? kx : kx - n) / Float(n)
        let fy = Float(ky <= n / 2 ? ky : ky - n) / Float(n)
        let f2 = fx * fx + fy * fy
        let highPass = pow(f2 / (lowCutoff * lowCutoff), 4)
        weight[ky * n + kx] = exp(-2 * Float.pi * Float.pi * sigma * sigma * f2) * highPass / (1 + highPass)
      }
    }

    currentRe = FocusMeter.buffer(n * n)
    currentIm = FocusMeter.buffer(n * n)
    previousRe = FocusMeter.buffer(n * n)
    previousIm = FocusMeter.buffer(n * n)
    productRe = FocusMeter.buffer(n * n)
    productIm = FocusMeter.buffer(n * n)
    power = FocusMeter.buffer(n * n)
  }

  deinit {
    vDSP_destroy_fftsetup(setup)
    for pointer in [window, weight, currentRe, currentIm, previousRe, previousIm, productRe, productIm, power] {
      pointer.deallocate()
    }
  }

  /// Compares `image` with the one from the last call. Nil on the first call.
  ///
  /// - Parameter shift: how far the image moved since the last one, in its own pixels, as the
  ///   tracker measured it. Only matches within a pixel or so of it count, so noise gets few
  ///   chances to line up by luck.
  func measure(_ image: UnsafePointer<Float>, shift: SIMD2<Float>) -> Reading? {
    let length = vDSP_Length(count)
    var mean: Float = 0
    vDSP_meanv(image, 1, &mean, length)
    var negativeMean = -mean
    vDSP_vsadd(image, 1, &negativeMean, currentRe, 1, length)
    vDSP_vmul(currentRe, 1, window, 1, currentRe, 1, length)
    vDSP_vclr(currentIm, 1, length)
    var current = DSPSplitComplex(realp: currentRe, imagp: currentIm)
    vDSP_fft2d_zip(setup, &current, 1, 0, log2n, log2n, FFTDirection(kFFTDirection_Forward))

    vDSP_zvmags(&current, 1, power, 1, length)
    var energy: Float = 0
    vDSP_dotpr(power, 1, weight, 1, &energy, length)

    defer {
      swap(&currentRe, &previousRe)
      swap(&currentIm, &previousIm)
      previousEnergy = energy
      hasPrevious = true
    }
    guard hasPrevious else { return nil }

    // Weighted cross-power spectrum, back to the spatial domain: the correlation at every shift.
    var previous = DSPSplitComplex(realp: previousRe, imagp: previousIm)
    var product = DSPSplitComplex(realp: productRe, imagp: productIm)
    vDSP_zvmul(&previous, 1, &current, 1, &product, 1, length, -1)
    vDSP_vmul(productRe, 1, weight, 1, productRe, 1, length)
    vDSP_vmul(productIm, 1, weight, 1, productIm, 1, length)
    vDSP_fft2d_zip(setup, &product, 1, 0, log2n, log2n, FFTDirection(kFFTDirection_Inverse))

    // The highest point within a pixel of where the tracker says the image went.
    let cx = Int(shift.x.rounded())
    let cy = Int(shift.y.rounded())
    var peak = -Float.infinity
    var px = cx
    var py = cy
    for dy in -1...1 {
      for dx in -1...1 where value(cx + dx, cy + dy) > peak {
        peak = value(cx + dx, cy + dy)
        px = cx + dx
        py = cy + dy
      }
    }
    guard peak > 0 else { return Reading(detail: 0, match: 0) }

    // Between whole pixels the samples miss the top: fit a Gaussian through three each way and
    // take its top, within half a pixel.
    let center = log(peak)
    var logPeak = center
    for (left, right) in [(value(px - 1, py), value(px + 1, py)), (value(px, py - 1), value(px, py + 1))] where left > 0 && right > 0 {
      let slope = (log(right) - log(left)) / 2
      let curve = (log(left) + log(right)) / 2 - center
      guard curve < -1e-6 else { continue }
      let offset = min(max(-slope / (2 * curve), -0.5), 0.5)
      logPeak += slope * offset + curve * offset * offset
    }
    let shared = exp(logPeak)

    // The FFTs are unscaled, so the correlation is n² times its spatial sum (Parseval).
    let detail = (shared / (Float(count) * windowEnergy)).squareRoot() / max(mean, 1)
    let match = min(shared / max((energy * previousEnergy).squareRoot(), .leastNormalMagnitude), 1)
    return Reading(detail: detail, match: match)
  }

  /// Correlation surface value with wrap-around indexing.
  private func value(_ x: Int, _ y: Int) -> Float {
    productRe[((y % n + n) % n) * n + (x % n + n) % n]
  }

  private static func buffer(_ count: Int) -> UnsafeMutablePointer<Float> {
    let pointer = UnsafeMutablePointer<Float>.allocate(capacity: count)
    pointer.initialize(repeating: 0, count: count)
    return pointer
  }
}
