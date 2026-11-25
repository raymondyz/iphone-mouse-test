import Accelerate
import CoreGraphics
import CoreVideo

/// Turns a camera frame into what the tracker needs: a small square image from the middle of the
/// frame and its mean brightness, plus a full-resolution patch from the very middle, where a lift's
/// blur shows (FocusMeter).
final class FrameSampler {
  struct Frame {
    /// Mean luma of the tracked region, 0 to 255.
    var brightness: Float
  }

  /// Side of the full-resolution patch. Downsampling would hide the blur from a small lift.
  static let patchSize = 128

  let n: Int
  /// The downsampled n×n region as floats, valid until the next `sample` call.
  let image: UnsafeMutablePointer<Float>
  /// The full-resolution patch as floats, valid until the next `sample` call.
  let patch: UnsafeMutablePointer<Float>
  /// Full-resolution pixels per pixel of `image`, as of the last `sample` call.
  private(set) var scale: Float = 1

  private let small: UnsafeMutablePointer<UInt8>
  private var temp: UnsafeMutableRawPointer?
  private var tempSize = 0
  private var tempKey = 0

  init(n: Int) {
    self.n = n
    image = UnsafeMutablePointer<Float>.allocate(capacity: n * n)
    image.initialize(repeating: 0, count: n * n)
    small = UnsafeMutablePointer<UInt8>.allocate(capacity: n * n)
    small.initialize(repeating: 0, count: n * n)
    let patchCount = Self.patchSize * Self.patchSize
    patch = UnsafeMutablePointer<Float>.allocate(capacity: patchCount)
    patch.initialize(repeating: 0, count: patchCount)
  }

  deinit {
    image.deallocate()
    patch.deallocate()
    small.deallocate()
    temp?.deallocate()
  }

  func sample(_ pixelBuffer: CVPixelBuffer, regionFraction: Double) -> Frame? {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

    guard
      CVPixelBufferGetPlaneCount(pixelBuffer) >= 1,
      let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)
    else {
      return nil
    }
    let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
    let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
    let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    let shortSide = min(width, height)
    guard shortSide >= max(n, Self.patchSize) else { return nil }

    // Downsample a large centered square so fast moves stay inside it.
    let fraction = min(max(regionFraction, 0.1), 1)
    let side = max(n, Int(Double(shortSide) * fraction))
    let x0 = (width - side) / 2
    let y0 = (height - side) / 2
    var source = vImage_Buffer(
      data: base.advanced(by: y0 * rowBytes + x0),
      height: vImagePixelCount(side),
      width: vImagePixelCount(side),
      rowBytes: rowBytes
    )
    var destination = vImage_Buffer(
      data: UnsafeMutableRawPointer(small),
      height: vImagePixelCount(n),
      width: vImagePixelCount(n),
      rowBytes: n
    )
    if side != tempKey {
      let size = vImageScale_Planar8(&source, &destination, nil, vImage_Flags(kvImageGetTempBufferSize))
      if size > tempSize {
        temp?.deallocate()
        temp = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 64)
        tempSize = size
      }
      tempKey = side
    }
    guard vImageScale_Planar8(&source, &destination, temp, vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
      return nil
    }
    vDSP_vfltu8(small, 1, image, 1, vDSP_Length(n * n))
    var brightness: Float = 0
    vDSP_meanv(image, 1, &brightness, vDSP_Length(n * n))
    scale = Float(side) / Float(n)

    let size = Self.patchSize
    let px0 = (width - size) / 2
    let py0 = (height - size) / 2
    let pixels = base.assumingMemoryBound(to: UInt8.self)
    for y in 0..<size {
      vDSP_vfltu8(pixels + (py0 + y) * rowBytes + px0, 1, patch + y * size, 1, vDSP_Length(size))
    }

    return Frame(brightness: brightness)
  }

  /// Grayscale image of the last sampled region, in camera orientation.
  func makePreview() -> CGImage? {
    let data = Data(bytes: small, count: n * n)
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    return CGImage(
      width: n,
      height: n,
      bitsPerComponent: 8,
      bitsPerPixel: 8,
      bytesPerRow: n,
      space: CGColorSpaceCreateDeviceGray(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
      provider: provider,
      decode: nil,
      shouldInterpolate: false,
      intent: .defaultIntent
    )
  }
}
