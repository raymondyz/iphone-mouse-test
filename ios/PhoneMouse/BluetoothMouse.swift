import CoreBluetooth
import UIKit

/// Makes the phone a Bluetooth LE mouse (HID over GATT), so the computer needs no app at all.
///
/// iOS refuses the HID service under its short UUID (0x1812) but accepts the same service written
/// out in 128-bit form, and the same trick gets descriptors such as Report Reference past
/// CoreBluetooth's checks. So every UUID in the GATT tree uses the long form. Background in
/// docs/iphone-bluetooth-hid-findings.md. The layout follows darwin-bt-remote, which pairs with
/// macOS, Windows, Linux and iPadOS.
///
/// There are two ways to connect:
/// - Most computers pair from their own Bluetooth settings, finding the phone by its advertisement.
/// - A Mac on the same Apple ID as the phone is already paired with it through iCloud, so it never
///   lists the phone as a new device. Instead the phone connects to the Mac (`findHosts`, then
///   `connectHost`), and the Mac then finds the mouse service and starts using it. The phone
///   remembers that Mac and reconnects to it on launch.
///
/// Motion and scrolling are added up between reports and sent at most once per report interval, so
/// reports never pile up in the Bluetooth queue and add lag. Button changes go out at once, each in its own
/// report, so a quick tap can't be merged away. Safe to call from any thread.
final class BluetoothMouse: NSObject, CBPeripheralManagerDelegate, CBCentralManagerDelegate {
  static let name = "Phone Mouse"

  /// A nearby device the phone could connect to, from a `findHosts` scan.
  struct HostCandidate: Identifiable, Equatable {
    let id: UUID
    var name: String
    var rssi: Int
  }

  /// The Mac the phone connects to itself, for the same-Apple-ID case.
  struct HostLink: Equatable {
    enum State: Equatable {
      case none
      case connecting
      case connected
      case failed(String)
    }

    var name: String?
    var state = State.none
    var scanning = false
  }

  private enum UUIDs {
    static let hidService = CBUUID(string: "00001812-0000-1000-8000-00805F9B34FB")
    /// The advertisement takes the short form; the long one wouldn't fit in the 31-byte packet.
    static let hidServiceAdvertised = CBUUID(string: "1812")
    static let deviceInformationService = CBUUID(string: "0000180A-0000-1000-8000-00805F9B34FB")
    static let batteryService = CBUUID(string: "0000180F-0000-1000-8000-00805F9B34FB")
    static let reportReference = CBUUID(string: "00002908-0000-1000-8000-00805F9B34FB")
    static let batteryLevel = CBUUID(string: "00002A19-0000-1000-8000-00805F9B34FB")
    static let modelNumber = CBUUID(string: "00002A24-0000-1000-8000-00805F9B34FB")
    static let manufacturerName = CBUUID(string: "00002A29-0000-1000-8000-00805F9B34FB")
    static let hidInformation = CBUUID(string: "00002A4A-0000-1000-8000-00805F9B34FB")
    static let reportMap = CBUUID(string: "00002A4B-0000-1000-8000-00805F9B34FB")
    static let hidControlPoint = CBUUID(string: "00002A4C-0000-1000-8000-00805F9B34FB")
    static let report = CBUUID(string: "00002A4D-0000-1000-8000-00805F9B34FB")
    static let protocolMode = CBUUID(string: "00002A4E-0000-1000-8000-00805F9B34FB")
    static let pnpID = CBUUID(string: "00002A50-0000-1000-8000-00805F9B34FB")
    /// Apple's Continuity service. Best effort: finds Apple devices already linked to this phone
    /// even when their advertisements carry no name.
    static let appleContinuity = CBUUID(string: "D0611E78-BBB4-4591-A5F8-487910AE4366")
  }

  private static let reportID: UInt8 = 1
  private static let appleCompanyID: UInt16 = 0x004C
  private static let savedHostIDKey = "bluetooth.host.id"
  private static let savedHostNameKey = "bluetooth.host.name"
  private static let scanSeconds = 15.0

  /// One input report, ID 1, sent as 6 bytes: buttons (3 bits + 5 padding), X and Y as signed
  /// 16-bit relative values, and a signed 8-bit wheel. 16-bit motion keeps a fast flick from
  /// overflowing a single report.
  private static let reportMap = Data([
    0x05, 0x01, // Usage Page (Generic Desktop)
    0x09, 0x02, // Usage (Mouse)
    0xA1, 0x01, // Collection (Application)
    0x85, reportID, //   Report ID (1)
    0x09, 0x01, //   Usage (Pointer)
    0xA1, 0x00, //   Collection (Physical)
    0x05, 0x09, //     Usage Page (Button)
    0x19, 0x01, //     Usage Minimum (1)
    0x29, 0x03, //     Usage Maximum (3)
    0x15, 0x00, //     Logical Minimum (0)
    0x25, 0x01, //     Logical Maximum (1)
    0x75, 0x01, //     Report Size (1)
    0x95, 0x03, //     Report Count (3)
    0x81, 0x02, //     Input (Data, Variable, Absolute)
    0x75, 0x05, //     Report Size (5)
    0x95, 0x01, //     Report Count (1)
    0x81, 0x03, //     Input (Constant): padding
    0x05, 0x01, //     Usage Page (Generic Desktop)
    0x09, 0x30, //     Usage (X)
    0x09, 0x31, //     Usage (Y)
    0x16, 0x01, 0x80, //     Logical Minimum (-32767)
    0x26, 0xFF, 0x7F, //     Logical Maximum (32767)
    0x75, 0x10, //     Report Size (16)
    0x95, 0x02, //     Report Count (2)
    0x81, 0x06, //     Input (Data, Variable, Relative)
    0x09, 0x38, //     Usage (Wheel)
    0x15, 0x81, //     Logical Minimum (-127)
    0x25, 0x7F, //     Logical Maximum (127)
    0x75, 0x08, //     Report Size (8)
    0x95, 0x01, //     Report Count (1)
    0x81, 0x06, //     Input (Data, Variable, Relative)
    0xC0, //   End Collection
    0xC0, // End Collection
  ])

  /// HID 1.11, no country code, normally connectable.
  private static let hidInformation = Data([0x11, 0x01, 0x00, 0x02])
  /// Bluetooth SIG vendor source, test vendor ID 0xFFFF, product 0x504D ("PM"), version 1.0.
  private static let pnpID = Data([0x01, 0xFF, 0xFF, 0x4D, 0x50, 0x00, 0x01])

  private enum Setup {
    case none
    case adding
    case ready
  }

  /// Called on the main thread.
  var onHostsChanged: (([HostCandidate]) -> Void)?
  var onHostLinkChanged: ((HostLink) -> Void)?

  // Everything below is touched only on `queue`.
  private let queue = DispatchQueue(label: "bluetooth.mouse", qos: .userInteractive)
  private var manager: CBPeripheralManager?
  private var central: CBCentralManager?
  private var enabled = false
  private var setup = Setup.none
  private var inputReport: CBMutableCharacteristic?
  private var batteryLevelCharacteristic: CBMutableCharacteristic?
  private var subscribers = Set<UUID>()
  private var waitingForReady = false
  private var reportInterval = 0.008

  private var buttons: UInt8 = 0
  private var pendingX = 0.0
  private var pendingY = 0.0
  /// Wheel notches not sent yet.
  private var pendingWheel = 0
  /// Reports that must go out in order before any more motion: button changes, and a motion
  /// report the Bluetooth queue refused.
  private var queuedReports: [Data] = []
  private var lastSend = 0.0
  private var flushScheduled = false
  private var batteryLevel: UInt8 = 100

  private var sentInWindow = 0
  private var windowStart = 0.0
  private var reportsPerSecond = 0

  private var peripheralCache: [UUID: CBPeripheral] = [:]
  private var candidates: [UUID: HostCandidate] = [:]
  private var host: CBPeripheral?
  private var hostLink = HostLink(name: UserDefaults.standard.string(forKey: BluetoothMouse.savedHostNameKey))
  private var scanToken = 0

  private let statusLock = NSLock()
  private var currentStatus = "Bluetooth mouse off"
  /// Main thread only.
  private var batteryObserver: NSObjectProtocol?

  var status: String {
    statusLock.withLock { currentStatus }
  }

  // MARK: - API

  /// Call on the main thread.
  func configure(enabled: Bool, reportIntervalMillis: Double) {
    if enabled {
      startBatteryMonitoring()
    }
    queue.async { [self] in
      reportInterval = max(reportIntervalMillis, 1) / 1000
      guard enabled != self.enabled else { return }
      self.enabled = enabled
      if enabled {
        setStatus("Starting Bluetooth…")
        if central == nil {
          // The central comes first: darwin-bt-remote registers for connection events before
          // adding the HID services. The peripheral manager starts once the central is ready.
          central = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        } else if let manager {
          setUpServices(manager)
          reconnectSavedHost()
        } else {
          startPeripheralManager()
        }
      } else {
        tearDown()
      }
    }
  }

  /// Adds motion, in mouse counts. Fractions carry over to the next report.
  func move(dx: Double, dy: Double) {
    queue.async { [self] in
      guard setup == .ready, !subscribers.isEmpty else { return }
      pendingX += dx
      pendingY += dy
      schedulePump()
    }
  }

  /// Adds wheel notches. Positive scrolls up, like rolling a wheel away from you.
  func scroll(_ notches: Int) {
    queue.async { [self] in
      guard setup == .ready, !subscribers.isEmpty else { return }
      pendingWheel += notches
      schedulePump()
    }
  }

  /// Bit 0 left, bit 1 right, bit 2 middle.
  func setButtons(_ newButtons: UInt8) {
    queue.async { [self] in
      guard newButtons != buttons else { return }
      if setup == .ready && !subscribers.isEmpty {
        // Motion so far goes out with the old button state, so the click lands where the cursor is.
        let pending = takePending()
        if !pending.isEmpty {
          queuedReports.append(makeReport(buttons: buttons, pending))
        }
        queuedReports.append(makeReport(buttons: newButtons))
      }
      buttons = newButtons
      pump()
    }
  }

  /// Scans for nearby devices to connect to, for a Mac on the same Apple ID.
  func findHosts() {
    queue.async { [self] in
      guard let central, central.state == .poweredOn else {
        hostLink.state = .failed("Bluetooth isn't ready yet")
        publishHostLink()
        return
      }
      candidates.removeAll()
      for peripheral in central.retrieveConnectedPeripherals(withServices: [UUIDs.appleContinuity]) {
        addCandidate(peripheral, name: peripheral.name, rssi: 0)
      }
      publishHosts()
      central.scanForPeripherals(withServices: nil, options: nil)
      hostLink.scanning = true
      publishHostLink()
      scanToken += 1
      let token = scanToken
      queue.asyncAfter(deadline: .now() + Self.scanSeconds) { [self] in
        if token == scanToken {
          stopHostScan()
        }
      }
    }
  }

  /// Connects to a device from `findHosts`, remembers it, and reconnects to it on later launches.
  func connectHost(_ id: UUID) {
    queue.async { [self] in
      guard let central else { return }
      stopHostScan()
      guard let peripheral = peripheralCache[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first else {
        hostLink.state = .failed("That device is gone. Scan again.")
        publishHostLink()
        return
      }
      if let host, host.identifier != id {
        central.cancelPeripheralConnection(host)
      }
      let name = candidates[id]?.name ?? peripheral.name ?? "Mac"
      UserDefaults.standard.set(id.uuidString, forKey: Self.savedHostIDKey)
      UserDefaults.standard.set(name, forKey: Self.savedHostNameKey)
      hostLink.name = name
      connect(peripheral)
    }
  }

  /// Drops the remembered Mac.
  func forgetHost() {
    queue.async { [self] in
      if let host {
        central?.cancelPeripheralConnection(host)
      }
      host = nil
      UserDefaults.standard.removeObject(forKey: Self.savedHostIDKey)
      UserDefaults.standard.removeObject(forKey: Self.savedHostNameKey)
      hostLink.name = nil
      hostLink.state = .none
      publishHostLink()
      updateStatus()
    }
  }

  // MARK: - Sending

  private func schedulePump() {
    guard !waitingForReady else { return }
    let wait = reportInterval - (CACurrentMediaTime() - lastSend)
    if wait <= 0 {
      pump()
      return
    }
    guard !flushScheduled else { return }
    flushScheduled = true
    queue.asyncAfter(deadline: .now() + wait) { [weak self] in
      guard let self else { return }
      self.flushScheduled = false
      self.pump()
    }
  }

  private func pump() {
    guard let manager, let inputReport, setup == .ready, !subscribers.isEmpty else {
      // Nobody listening: drop it, or the cursor would jump when a host connects.
      queuedReports.removeAll()
      clearPending()
      return
    }
    guard !waitingForReady else { return }

    while let next = queuedReports.first {
      guard send(next, manager, inputReport) else { return }
      queuedReports.removeFirst()
    }

    let pending = takePending()
    guard !pending.isEmpty else { return }
    let report = makeReport(buttons: buttons, pending)
    if !send(report, manager, inputReport) {
      queuedReports.append(report)
    }
  }

  private func send(_ report: Data, _ manager: CBPeripheralManager, _ characteristic: CBMutableCharacteristic) -> Bool {
    // False means the Bluetooth queue is full; peripheralManagerIsReady(toUpdateSubscribers:) follows.
    guard manager.updateValue(report, for: characteristic, onSubscribedCentrals: nil) else {
      waitingForReady = true
      return false
    }
    let now = CACurrentMediaTime()
    lastSend = now
    sentInWindow += 1
    if now - windowStart >= 1 {
      reportsPerSecond = Int((Double(sentInWindow) / (now - windowStart)).rounded())
      sentInWindow = 0
      windowStart = now
      updateStatus()
    }
    return true
  }

  /// What one report can carry of the motion and scrolling added up so far.
  private struct Pending {
    var dx: Int16 = 0
    var dy: Int16 = 0
    var wheel: Int8 = 0

    var isEmpty: Bool {
      dx == 0 && dy == 0 && wheel == 0
    }
  }

  /// Takes the whole counts that fit in one report; fractions and overflow stay for the next.
  private func takePending() -> Pending {
    var pending = Pending()
    pending.dx = Int16(min(max(pendingX, -32767), 32767).rounded(.towardZero))
    pending.dy = Int16(min(max(pendingY, -32767), 32767).rounded(.towardZero))
    pending.wheel = Int8(min(max(pendingWheel, -127), 127))
    pendingX -= Double(pending.dx)
    pendingY -= Double(pending.dy)
    pendingWheel -= Int(pending.wheel)
    return pending
  }

  private func clearPending() {
    pendingX = 0
    pendingY = 0
    pendingWheel = 0
  }

  private func makeReport(buttons: UInt8, _ pending: Pending = Pending()) -> Data {
    let x = UInt16(bitPattern: pending.dx)
    let y = UInt16(bitPattern: pending.dy)
    let wheel = UInt8(bitPattern: pending.wheel)
    return Data([buttons & 0x07, UInt8(x & 0xFF), UInt8(x >> 8), UInt8(y & 0xFF), UInt8(y >> 8), wheel])
  }

  // MARK: - GATT

  private func startPeripheralManager() {
    guard manager == nil else { return }
    manager = CBPeripheralManager(
      delegate: self,
      queue: queue,
      options: [CBPeripheralManagerOptionShowPowerAlertKey: true]
    )
  }

  /// Services go in one at a time, battery, then device information, then HID, each after the
  /// previous one is confirmed. Advertising starts once HID is in.
  private func setUpServices(_ manager: CBPeripheralManager) {
    guard enabled, manager.state == .poweredOn, setup == .none else { return }
    setup = .adding
    setStatus("Setting up Bluetooth…")
    manager.add(makeBatteryService())
  }

  private func tearDown() {
    stopHostScan()
    if let host {
      central?.cancelPeripheralConnection(host)
    }
    hostLink.state = .none
    publishHostLink()
    manager?.stopAdvertising()
    manager?.removeAllServices()
    resetConnectionState()
    setStatus("Bluetooth mouse off")
  }

  private func resetConnectionState() {
    setup = .none
    inputReport = nil
    batteryLevelCharacteristic = nil
    subscribers.removeAll()
    waitingForReady = false
    queuedReports.removeAll()
    clearPending()
  }

  private func makeBatteryService() -> CBMutableService {
    let service = CBMutableService(type: UUIDs.batteryService, primary: true)
    let level = CBMutableCharacteristic(
      type: UUIDs.batteryLevel,
      properties: [.read, .notifyEncryptionRequired],
      value: nil,
      permissions: .readEncryptionRequired
    )
    service.characteristics = [level]
    batteryLevelCharacteristic = level
    return service
  }

  private func makeDeviceInformationService() -> CBMutableService {
    let service = CBMutableService(type: UUIDs.deviceInformationService, primary: true)
    service.characteristics = [
      CBMutableCharacteristic(type: UUIDs.manufacturerName, properties: .read, value: Data(Self.name.utf8), permissions: .readable),
      CBMutableCharacteristic(type: UUIDs.modelNumber, properties: .read, value: Data("Prototype".utf8), permissions: .readable),
      CBMutableCharacteristic(type: UUIDs.pnpID, properties: .read, value: Self.pnpID, permissions: .readable),
    ]
    return service
  }

  private func makeHIDService() -> CBMutableService {
    let service = CBMutableService(type: UUIDs.hidService, primary: true)
    let controlPoint = CBMutableCharacteristic(
      type: UUIDs.hidControlPoint,
      properties: .writeWithoutResponse,
      value: nil,
      permissions: .writeEncryptionRequired
    )
    // Left unencrypted on purpose: hosts write Protocol Mode before pairing, and requiring
    // encryption here can hang pairing. No extended properties on it either.
    let protocolMode = CBMutableCharacteristic(
      type: UUIDs.protocolMode,
      properties: [.read, .writeWithoutResponse],
      value: nil,
      permissions: [.readable, .writeable]
    )
    let information = CBMutableCharacteristic(
      type: UUIDs.hidInformation,
      properties: .read,
      value: Self.hidInformation,
      permissions: .readEncryptionRequired
    )
    let map = CBMutableCharacteristic(
      type: UUIDs.reportMap,
      properties: .read,
      value: Self.reportMap,
      permissions: .readEncryptionRequired
    )
    // Encryption on reads and on subscribing makes the host bond before it gets input.
    // Without it, the host connects and subscribes but no pointer ever moves.
    let input = CBMutableCharacteristic(
      type: UUIDs.report,
      properties: [.read, .notifyEncryptionRequired],
      value: nil,
      permissions: .readEncryptionRequired
    )
    input.descriptors = [
      CBMutableDescriptor(type: UUIDs.reportReference, value: Data([Self.reportID, 0x01])),
    ]
    service.characteristics = [controlPoint, protocolMode, information, map, input]
    inputReport = input
    return service
  }

  // MARK: - Connecting to a Mac on the same Apple ID

  private func connect(_ peripheral: CBPeripheral) {
    guard let central else { return }
    host = peripheral
    peripheralCache[peripheral.identifier] = peripheral
    // iOS keeps a connection request open until the device is in range, so this also covers
    // a Mac that's asleep or out of range.
    central.connect(peripheral, options: nil)
    hostLink.state = .connecting
    publishHostLink()
    updateStatus()
  }

  private func reconnectSavedHost() {
    guard
      enabled,
      let central,
      central.state == .poweredOn,
      let saved = UserDefaults.standard.string(forKey: Self.savedHostIDKey),
      let id = UUID(uuidString: saved),
      let peripheral = central.retrievePeripherals(withIdentifiers: [id]).first
    else {
      return
    }
    connect(peripheral)
  }

  private func stopHostScan() {
    if central?.state == .poweredOn {
      central?.stopScan()
    }
    if hostLink.scanning {
      hostLink.scanning = false
      publishHostLink()
    }
  }

  private func addCandidate(_ peripheral: CBPeripheral, name: String?, rssi: Int) {
    peripheralCache[peripheral.identifier] = peripheral
    guard let name, !name.isEmpty else { return }
    candidates[peripheral.identifier] = HostCandidate(id: peripheral.identifier, name: name, rssi: rssi)
  }

  private func publishHosts() {
    let list = candidates.values.sorted { $0.rssi > $1.rssi }
    DispatchQueue.main.async { [weak self] in
      self?.onHostsChanged?(list)
    }
  }

  private func publishHostLink() {
    let link = hostLink
    DispatchQueue.main.async { [weak self] in
      self?.onHostLinkChanged?(link)
    }
  }

  // MARK: - Status

  private func updateStatus() {
    guard enabled else {
      setStatus("Bluetooth mouse off")
      return
    }
    guard manager?.state == .poweredOn else { return }
    switch setup {
    case .none, .adding:
      setStatus("Setting up Bluetooth…")
    case .ready where !subscribers.isEmpty:
      setStatus("Connected over Bluetooth · \(reportsPerSecond) reports/s")
    case .ready:
      let name = hostLink.name ?? "the Mac"
      switch hostLink.state {
      case .connected:
        setStatus("Linked to \(name). Waiting for it to start using the mouse…")
      case .connecting:
        setStatus("Connecting to \(name)…")
      case .none, .failed:
        setStatus("Not connected. Same Apple ID as the Mac: Settings › Find Mac. Otherwise pair from the computer's Bluetooth settings.")
      }
    }
  }

  private func setStatus(_ text: String) {
    statusLock.withLock { currentStatus = text }
  }

  // MARK: - Battery (main thread)

  private func startBatteryMonitoring() {
    guard batteryObserver == nil else { return }
    UIDevice.current.isBatteryMonitoringEnabled = true
    batteryObserver = NotificationCenter.default.addObserver(
      forName: UIDevice.batteryLevelDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.updateBatteryLevel()
    }
    updateBatteryLevel()
  }

  private func updateBatteryLevel() {
    let level = UIDevice.current.batteryLevel
    let percent = level < 0 ? UInt8(100) : UInt8(min(max(level, 0), 1) * 100)
    queue.async { [self] in
      batteryLevel = percent
      if setup == .ready, let manager, let batteryLevelCharacteristic {
        _ = manager.updateValue(Data([percent]), for: batteryLevelCharacteristic, onSubscribedCentrals: nil)
      }
    }
  }

  // MARK: - CBCentralManagerDelegate

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    if central.state == .poweredOn {
      central.registerForConnectionEvents(options: nil)
    } else {
      hostLink.state = .none
      hostLink.scanning = false
      publishHostLink()
    }
    // Any settled state lets the peripheral side start; it reports Bluetooth problems to the user.
    guard enabled, central.state != .unknown, central.state != .resetting else { return }
    startPeripheralManager()
    reconnectSavedHost()
  }

  func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
    let rssi = RSSI.intValue
    let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
    // A Mac may advertise without a name; list strong unnamed Apple devices so it can still be picked.
    let name = advertisedName ?? (isApple(advertisementData) && rssi > -65 && rssi < 0 ? "Unnamed Apple device" : nil)
    addCandidate(peripheral, name: name, rssi: rssi)
    if name != nil {
      publishHosts()
    }
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    guard peripheral.identifier == host?.identifier else { return }
    hostLink.state = .connected
    if let name = peripheral.name, hostLink.name == nil {
      hostLink.name = name
    }
    publishHostLink()
    updateStatus()
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    guard peripheral.identifier == host?.identifier, enabled else { return }
    hostLink.state = .connecting
    publishHostLink()
    updateStatus()
    // Keep trying, after a pause so a Mac that drops the link right away can't cause a tight loop.
    // iOS then holds the request until the Mac is back in range.
    queue.asyncAfter(deadline: .now() + 1) { [self] in
      guard enabled, peripheral.identifier == host?.identifier else { return }
      connect(peripheral)
    }
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    guard peripheral.identifier == host?.identifier else { return }
    hostLink.state = .failed(error?.localizedDescription ?? "Couldn't connect")
    publishHostLink()
    updateStatus()
  }

  private func isApple(_ advertisementData: [String: Any]) -> Bool {
    guard let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, data.count >= 2 else {
      return false
    }
    let bytes = [UInt8](data.prefix(2))
    return UInt16(bytes[0]) | UInt16(bytes[1]) << 8 == Self.appleCompanyID
  }

  // MARK: - CBPeripheralManagerDelegate

  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    if peripheral.state != .poweredOn {
      // The system drops published services when Bluetooth goes away; they go back in on power-on.
      resetConnectionState()
    }
    switch peripheral.state {
    case .poweredOn:
      setUpServices(peripheral)
    case .poweredOff:
      setStatus("Bluetooth is off. Turn it on in Control Center.")
    case .unauthorized:
      setStatus("Bluetooth access is off. Turn it on in Settings › Privacy & Security › Bluetooth.")
    case .unsupported:
      setStatus("This phone can't act as a Bluetooth accessory.")
    default:
      setStatus("Starting Bluetooth…")
    }
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
    if let error {
      setup = .none
      setStatus("Couldn't add Bluetooth service \(service.uuid): \(error.localizedDescription)")
      return
    }
    switch service.uuid {
    case UUIDs.batteryService:
      peripheral.add(makeDeviceInformationService())
    case UUIDs.deviceInformationService:
      peripheral.add(makeHIDService())
    case UUIDs.hidService:
      setup = .ready
      peripheral.startAdvertising([
        CBAdvertisementDataLocalNameKey: Self.name,
        CBAdvertisementDataServiceUUIDsKey: [UUIDs.hidServiceAdvertised],
      ])
    default:
      break
    }
  }

  func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
    if let error {
      setStatus("Couldn't advertise over Bluetooth: \(error.localizedDescription)")
    } else {
      updateStatus()
    }
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
    if characteristic.uuid == UUIDs.report {
      subscribers.insert(central.identifier)
      peripheral.setDesiredConnectionLatency(.low, for: central)
      // Some hosts wait for a first report before they start using the device.
      clearPending()
      queuedReports = [makeReport(buttons: buttons)]
      pump()
      updateStatus()
    } else if characteristic.uuid == UUIDs.batteryLevel, let batteryLevelCharacteristic {
      _ = peripheral.updateValue(Data([batteryLevel]), for: batteryLevelCharacteristic, onSubscribedCentrals: [central])
    }
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
    guard characteristic.uuid == UUIDs.report else { return }
    subscribers.remove(central.identifier)
    updateStatus()
  }

  func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
    waitingForReady = false
    pump()
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
    let value: Data
    switch request.characteristic.uuid {
    case UUIDs.report:
      value = makeReport(buttons: buttons)
    case UUIDs.protocolMode:
      value = Data([0x01]) // report protocol
    case UUIDs.batteryLevel:
      value = Data([batteryLevel])
    default:
      peripheral.respond(to: request, withResult: .requestNotSupported)
      return
    }
    guard request.offset <= value.count else {
      peripheral.respond(to: request, withResult: .invalidOffset)
      return
    }
    request.value = value.subdata(in: request.offset..<value.count)
    peripheral.respond(to: request, withResult: .success)
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
    // Protocol Mode and Control Point writes need no action; a mouse with no boot mode ignores them.
    if let first = requests.first {
      peripheral.respond(to: first, withResult: .success)
    }
  }
}
