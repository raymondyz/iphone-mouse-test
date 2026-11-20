import ApplicationServices
import Darwin
import Foundation

/// Posting mouse events needs Accessibility access for whatever app runs this (Terminal, iTerm, VS Code).
func warnIfNoAccessibility() {
  let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
  guard !AXIsProcessTrustedWithOptions(options) else { return }
  print("""

  ⚠️  Accessibility access is off, so macOS will ignore the cursor events.
     System Settings › Privacy & Security › Accessibility: turn on the app you ran this from,
     then quit and restart the receiver.

  """)
}

/// IPv4 addresses on interfaces that are up, excluding loopback.
func localIPv4Addresses() -> [(interface: String, address: String)] {
  var result: [(interface: String, address: String)] = []
  var list: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&list) == 0, let first = list else { return result }
  defer { freeifaddrs(list) }

  for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
    let entry = pointer.pointee
    guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
    let flags = Int32(entry.ifa_flags)
    guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    let status = getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
    guard status == 0 else { continue }
    let name = String(cString: entry.ifa_name)
    let text = host.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    result.append((name, text))
  }
  return result
}
