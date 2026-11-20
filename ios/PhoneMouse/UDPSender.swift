import Foundation
import Network

/// Fire-and-forget UDP to the Mac receiver. Safe to call from any thread.
final class UDPSender {
  private let queue = DispatchQueue(label: "udp", qos: .userInteractive)
  private var connection: NWConnection?
  private var host = ""
  private var port: UInt16 = 0

  private let statusLock = NSLock()
  private var currentStatus = "Set the Mac's IP address in settings"

  var status: String {
    statusLock.withLock { currentStatus }
  }

  func configure(host: String, port: Int) {
    let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
    let clampedPort = UInt16(clamping: port)
    queue.async { [weak self] in
      guard let self, trimmed != self.host || clampedPort != self.port else { return }
      self.host = trimmed
      self.port = clampedPort
      self.connect()
    }
  }

  func send(_ data: Data) {
    queue.async { [weak self] in
      self?.connection?.send(content: data, completion: .idempotent)
    }
  }

  private func connect() {
    connection?.cancel()
    connection = nil
    guard !host.isEmpty, let port = NWEndpoint.Port(rawValue: port), port.rawValue > 0 else {
      setStatus("Set the Mac's IP address in settings")
      return
    }
    let parameters = NWParameters.udp
    // Ask Wi-Fi for its low-latency voice queue.
    parameters.serviceClass = .interactiveVoice
    let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
    let label = "\(host):\(port.rawValue)"
    connection.stateUpdateHandler = { [weak self, weak connection] state in
      guard let self, let connection, connection === self.connection else { return }
      switch state {
      case .preparing:
        self.setStatus("Connecting to \(label)…")
      case .ready:
        self.setStatus("Sending to \(label)")
      case .waiting(let error):
        self.setStatus("Waiting for \(label): \(error.localizedDescription)")
      case .failed(let error):
        self.setStatus("Link to \(label) failed: \(error.localizedDescription). Retrying…")
        self.queue.asyncAfter(deadline: .now() + 1) {
          if connection === self.connection { self.connect() }
        }
      default:
        break
      }
    }
    self.connection = connection
    connection.start(queue: queue)
  }

  private func setStatus(_ status: String) {
    statusLock.withLock { currentStatus = status }
  }
}
