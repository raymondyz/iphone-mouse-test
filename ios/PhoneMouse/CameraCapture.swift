import AVFoundation

struct CameraInfo {
  var name = "Starting camera…"
  var width = 0
  var height = 0
  var fps = 0.0
  var minExposureMicros = 20.0
  var maxExposureMicros = 4000.0
  var minISO = 25.0
  var maxISO = 3200.0
  var hasTorch = false
  /// Minimum focus distance in mm, or -1 if the camera doesn't report it.
  var minFocusMillimeters = -1
}

/// Everything that sets how bright the image is.
struct CameraLight: Equatable {
  var exposureMicros: Double
  var iso: Double
  /// 0 is off.
  var torchLevel: Double
}

/// Runs the back camera at its highest frame rate with focus, exposure and torch under manual control.
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
  /// Called on the frame queue for every frame.
  var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
  /// Called on the frame queue when the camera drops a frame.
  var onDrop: (() -> Void)?
  /// Called on the session queue.
  var onInfo: ((CameraInfo) -> Void)?
  var onError: ((String) -> Void)?

  private let session = AVCaptureSession()
  private let output = AVCaptureVideoDataOutput()
  private let sessionQueue = DispatchQueue(label: "camera.session")
  private let frameQueue = DispatchQueue(label: "camera.frames", qos: .userInteractive)
  private let deviceLock = NSLock()
  private var device: AVCaptureDevice?
  /// Guarded by `deviceLock`.
  private var currentInfo: CameraInfo?
  private var configuredChoice: CameraChoice?
  private var applied: CameraParams?
  /// The last light from auto light, used while `applied` leaves the light to it.
  private var autoLight: CameraLight?
  /// What the device was last set to, so unchanged values aren't sent again.
  private var deviceLight: CameraLight?
  private var torchWarned = false
  private var frameDuration = 1.0 / 30

  override init() {
    super.init()
    let center = NotificationCenter.default
    center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
      self?.sessionQueue.async { self?.reapply() }
    }
    center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
      self?.sessionQueue.async {
        guard let self else { return }
        if !self.session.isRunning { self.session.startRunning() }
        self.reapply()
      }
    }
  }

  var lensPosition: Float {
    deviceLock.lock()
    defer { deviceLock.unlock() }
    return device?.lensPosition ?? 0
  }

  /// The current camera's format limits, or nil before it's set up. Safe from any thread.
  var info: CameraInfo? {
    deviceLock.lock()
    defer { deviceLock.unlock() }
    return currentInfo
  }

  func apply(_ params: CameraParams) {
    sessionQueue.async { [weak self] in
      self?.applyOnQueue(params)
    }
  }

  /// From auto light. Ignored while the applied params set the light by hand.
  func setAutoLight(_ light: CameraLight) {
    sessionQueue.async { [weak self] in
      guard let self else { return }
      self.autoLight = light
      guard let params = self.applied, params.light == nil, let device = self.currentDevice() else { return }
      do {
        try device.lockForConfiguration()
        self.setLight(device, light, force: false)
        device.unlockForConfiguration()
      } catch {
        self.onError?("Couldn't set the camera's light: \(error.localizedDescription)")
      }
    }
  }

  /// One autofocus pass, after which focus stays locked.
  func refocus() {
    sessionQueue.async { [weak self] in
      guard let self, let device = self.currentDevice() else { return }
      do {
        try device.lockForConfiguration()
        self.autofocusOnce(device)
        device.unlockForConfiguration()
      } catch {
        self.onError?("Couldn't refocus: \(error.localizedDescription)")
      }
    }
  }

  // MARK: - Session

  private func applyOnQueue(_ params: CameraParams) {
    let previous = applied
    var freshDevice = false
    if configuredChoice != params.camera {
      configure(params.camera)
      freshDevice = true
    }
    guard let device = currentDevice() else { return }
    applied = params

    do {
      try device.lockForConfiguration()
      // With auto light, leave the light as it is: auto light sends its own. A new device starts
      // from auto light's last.
      if let light = params.light ?? (freshDevice ? autoLight : nil) {
        setLight(device, light, force: freshDevice)
      }
      if params.manualFocus {
        if device.isLockingFocusWithCustomLensPositionSupported {
          device.setFocusModeLocked(lensPosition: Float(min(max(params.lensPosition, 0), 1)), completionHandler: nil)
        }
      } else if freshDevice || previous?.manualFocus == true {
        autofocusOnce(device)
      }
      device.unlockForConfiguration()
    } catch {
      onError?("Couldn't configure the camera: \(error.localizedDescription)")
    }
  }

  private func configure(_ choice: CameraChoice) {
    configuredChoice = choice
    let type: AVCaptureDevice.DeviceType = choice == .ultraWide ? .builtInUltraWideCamera : .builtInWideAngleCamera
    // Physical cameras only: a virtual multi-camera device could switch lenses mid-use.
    guard
      let device = AVCaptureDevice.default(type, for: .video, position: .back)
        ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    else {
      onError?("No back camera found.")
      return
    }
    guard let best = bestFormat(for: device) else {
      onError?("\(device.localizedName) has no usable video format.")
      return
    }
    let (format, range) = best

    session.beginConfiguration()
    session.inputs.forEach { session.removeInput($0) }
    do {
      let input = try AVCaptureDeviceInput(device: device)
      guard session.canAddInput(input) else {
        session.commitConfiguration()
        onError?("Couldn't add \(device.localizedName) to the capture session.")
        return
      }
      session.addInput(input)
    } catch {
      session.commitConfiguration()
      onError?("Couldn't open \(device.localizedName): \(error.localizedDescription)")
      return
    }
    if session.outputs.isEmpty {
      output.alwaysDiscardsLateVideoFrames = true
      output.setSampleBufferDelegate(self, queue: frameQueue)
      if session.canAddOutput(output) {
        session.addOutput(output)
      }
    }
    output.videoSettings = [
      kCVPixelBufferPixelFormatTypeKey as String: CMFormatDescriptionGetMediaSubType(format.formatDescription),
    ]
    session.commitConfiguration()

    // Hold the lock across startRunning so the session can't swap the format back.
    do {
      try device.lockForConfiguration()
      device.activeFormat = format
      device.activeVideoMinFrameDuration = range.minFrameDuration
      device.activeVideoMaxFrameDuration = range.minFrameDuration
      if device.isAutoFocusRangeRestrictionSupported {
        device.autoFocusRangeRestriction = .near
      }
      if device.isLowLightBoostSupported {
        device.automaticallyEnablesLowLightBoostWhenAvailable = false
      }
      if format.isVideoHDRSupported {
        device.automaticallyAdjustsVideoHDREnabled = false
        device.isVideoHDREnabled = false
      }
      device.isSubjectAreaChangeMonitoringEnabled = false
      if let connection = output.connection(with: .video), connection.isVideoStabilizationSupported {
        connection.preferredVideoStabilizationMode = .off
      }
      if !session.isRunning {
        session.startRunning()
      }
      device.unlockForConfiguration()
    } catch {
      onError?("Couldn't lock \(device.localizedName): \(error.localizedDescription)")
      return
    }

    frameDuration = range.minFrameDuration.seconds
    let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
    let info = CameraInfo(
      name: device.localizedName,
      width: Int(dimensions.width),
      height: Int(dimensions.height),
      fps: range.maxFrameRate,
      minExposureMicros: format.minExposureDuration.seconds * 1e6,
      maxExposureMicros: min(format.maxExposureDuration.seconds, frameDuration) * 1e6,
      minISO: Double(format.minISO),
      maxISO: Double(format.maxISO),
      hasTorch: device.hasTorch,
      minFocusMillimeters: device.minimumFocusDistance
    )
    deviceLock.lock()
    self.device = device
    currentInfo = info
    deviceLock.unlock()
    deviceLight = nil
    onInfo?(info)
  }

  /// Highest frame rate first, then widest field of view, then full-range pixels, then fewest pixels.
  private func bestFormat(for device: AVCaptureDevice) -> (AVCaptureDevice.Format, AVFrameRateRange)? {
    let fullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    let videoRange = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    let candidates = device.formats.compactMap { format -> (AVCaptureDevice.Format, AVFrameRateRange)? in
      let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
      guard subtype == fullRange || subtype == videoRange else { return nil }
      guard let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else {
        return nil
      }
      return (format, range)
    }
    func score(_ candidate: (AVCaptureDevice.Format, AVFrameRateRange)) -> (Double, Float, Int, Int) {
      let (format, range) = candidate
      let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
      let isFullRange = CMFormatDescriptionGetMediaSubType(format.formatDescription) == fullRange ? 1 : 0
      return (range.maxFrameRate.rounded(), format.videoFieldOfView.rounded(), isFullRange, -Int(dimensions.width) * Int(dimensions.height))
    }
    return candidates.max { score($0) < score($1) }
  }

  // MARK: - Device settings (call with the device locked)

  /// Only sends what changed since last time, unless `force`.
  private func setLight(_ device: AVCaptureDevice, _ light: CameraLight, force: Bool) {
    let previous = force ? nil : deviceLight
    if previous?.exposureMicros != light.exposureMicros || previous?.iso != light.iso {
      setExposure(device, light)
    }
    // Also retry a torch that should be on but isn't, as after the phone cooled down.
    if previous?.torchLevel != light.torchLevel || (light.torchLevel >= 0.01 && !device.isTorchActive) {
      setTorch(device, light)
    }
    deviceLight = light
  }

  private func setExposure(_ device: AVCaptureDevice, _ light: CameraLight) {
    guard device.isExposureModeSupported(.custom) else { return }
    let format = device.activeFormat
    let shortest = format.minExposureDuration.seconds
    let longest = min(format.maxExposureDuration.seconds, frameDuration)
    let seconds = min(max(light.exposureMicros / 1e6, shortest), longest)
    let iso = Float(min(max(light.iso, Double(format.minISO)), Double(format.maxISO)))
    device.setExposureModeCustom(
      duration: CMTime(seconds: seconds, preferredTimescale: 1_000_000_000),
      iso: iso,
      completionHandler: nil
    )
  }

  private func setTorch(_ device: AVCaptureDevice, _ light: CameraLight) {
    guard device.hasTorch else { return }
    if light.torchLevel < 0.01 {
      if device.isTorchModeSupported(.off) {
        device.torchMode = .off
      }
      return
    }
    guard device.isTorchAvailable else {
      // Auto light sets the torch often; say so once.
      if !torchWarned {
        torchWarned = true
        onError?("Torch unavailable (the phone may be too hot).")
      }
      return
    }
    torchWarned = false
    do {
      try device.setTorchModeOn(level: min(Float(light.torchLevel), AVCaptureDevice.maxAvailableTorchLevel))
    } catch {
      onError?("Couldn't turn on the torch: \(error.localizedDescription)")
    }
  }

  private func autofocusOnce(_ device: AVCaptureDevice) {
    if device.isFocusPointOfInterestSupported {
      device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
    }
    if device.isFocusModeSupported(.autoFocus) {
      device.focusMode = .autoFocus
    }
  }

  /// The session can turn the torch off during an interruption, so set everything again.
  private func reapply() {
    guard let params = applied, let light = params.light ?? autoLight, let device = currentDevice() else { return }
    do {
      try device.lockForConfiguration()
      setLight(device, light, force: true)
      device.unlockForConfiguration()
    } catch {
      onError?("Couldn't restore camera settings: \(error.localizedDescription)")
    }
  }

  private func currentDevice() -> AVCaptureDevice? {
    deviceLock.lock()
    defer { deviceLock.unlock() }
    return device
  }

  // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    onFrame?(pixelBuffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
  }

  func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    onDrop?()
  }
}
