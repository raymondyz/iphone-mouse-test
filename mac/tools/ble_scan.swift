// Lists Bluetooth LE devices advertising nearby, to check whether the phone is advertising as a mouse.
// System Settings › Bluetooth only shows some nearby devices; this shows everything the Mac hears.
//
// Usage: swift mac/tools/ble_scan.swift [seconds]
// The first run asks for Bluetooth access for the app you run it from (Terminal, iTerm or VS Code).

import CoreBluetooth
import Foundation

final class Scanner: NSObject, CBCentralManagerDelegate {
  private var central: CBCentralManager?
  private var seen = Set<UUID>()
  private(set) var foundMouse = false

  func start() {
    central = CBCentralManager(delegate: self, queue: nil)
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    switch central.state {
    case .poweredOn:
      print("Scanning…")
      central.scanForPeripherals(withServices: nil, options: nil)
    case .unauthorized:
      print("Bluetooth access is off for this terminal app. Allow it in System Settings › Privacy & Security › Bluetooth.")
      exit(1)
    case .poweredOff:
      print("Bluetooth is off on this Mac.")
      exit(1)
    default:
      break
    }
  }

  func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
    guard seen.insert(peripheral.identifier).inserted else { return }
    let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
    let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []).map(\.uuidString)
    let isHID = services.contains { $0 == "1812" || $0.uppercased().hasPrefix("00001812") }
    // Skip anonymous beacons; they're most of the noise.
    guard name != nil || isHID else { return }
    if isHID { foundMouse = true }
    let marker = isHID ? "MOUSE/HID →" : "           "
    let serviceList = services.isEmpty ? "" : "  services: \(services.joined(separator: ", "))"
    print("\(marker) \(name ?? "(no name)")  rssi \(rssi)\(serviceList)")
  }
}

let seconds = Double(CommandLine.arguments.dropFirst().first ?? "") ?? 10
let scanner = Scanner()
scanner.start()
RunLoop.main.run(until: Date().addingTimeInterval(seconds))
print(scanner.foundMouse
  ? "Found a device advertising the HID (mouse) service."
  : "Nothing advertising the HID service. On the phone, check the app is open and its link line says \"Not paired yet\".")
