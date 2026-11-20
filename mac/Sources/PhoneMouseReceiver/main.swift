import Foundation
import Network

// Phone Mouse receiver: listens for motion packets from the iPhone app and moves the cursor.
// Usage: phone-mouse-receiver [--port 9876]

func parsePort() -> UInt16 {
  let arguments = CommandLine.arguments
  if let index = arguments.firstIndex(of: "--port"), index + 1 < arguments.count, let port = UInt16(arguments[index + 1]) {
    return port
  }
  return 9876
}

let port = parsePort()
let queue = DispatchQueue(label: "receiver", qos: .userInteractive)
let driver = CursorDriver()

func receive(on connection: NWConnection) {
  connection.receiveMessage { data, _, _, error in
    if let data, let packet = MousePacket.decode(data) {
      driver.handle(packet)
    }
    if error == nil {
      receive(on: connection)
    } else {
      connection.cancel()
    }
  }
}

warnIfNoAccessibility()

print("Phone Mouse receiver")
let addresses = localIPv4Addresses()
if addresses.isEmpty {
  print("No network addresses found. Connect to Wi-Fi, or plug in the phone with Personal Hotspot on.")
} else {
  print("Enter one of these in the phone app's settings (port \(port)):")
  for (interface, address) in addresses {
    print("  \(address)  (\(interface))")
  }
}

let listener: NWListener
do {
  let parameters = NWParameters.udp
  parameters.allowLocalEndpointReuse = true
  listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
} catch {
  print("Couldn't listen on UDP port \(port): \(error)")
  exit(1)
}

listener.stateUpdateHandler = { state in
  switch state {
  case .ready:
    print("Listening on UDP port \(port). Ctrl-C to quit.")
  case .failed(let error):
    print("Listener failed: \(error)")
    exit(1)
  default:
    break
  }
}
listener.newConnectionHandler = { connection in
  connection.start(queue: queue)
  receive(on: connection)
}
listener.start(queue: queue)
driver.startWatchdog(on: queue)
dispatchMain()
