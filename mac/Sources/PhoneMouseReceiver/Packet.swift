import Foundation

// Wire format shared with ios/PhoneMouse/Packet.swift. Keep the two in sync.
//
// One 32-byte UDP datagram per camera frame, plus one on every button change or scroll notch.
// Little-endian:
//    0  UInt32   magic 'PMSE'
//    4  UInt8    version
//    5  UInt8    buttons (bit 0 left, bit 1 right, bit 2 middle)
//    6  Int16    cumulative scroll, in wheel notches, wrapping; positive scrolls up
//    8  UInt32   session id, random per app launch
//   12  UInt32   sequence number
//   16  Float64  cumulative x, in cursor points
//   24  Float64  cumulative y, in cursor points
struct MousePacket {
  static let magic: UInt32 = 0x504D_5345
  static let version: UInt8 = 1
  static let size = 32

  var buttons: UInt8
  var scroll: Int16
  var session: UInt32
  var seq: UInt32
  var x: Double
  var y: Double

  static func decode(_ data: Data) -> MousePacket? {
    guard data.count == size else { return nil }
    return data.withUnsafeBytes { raw -> MousePacket? in
      func read<T: FixedWidthInteger>(_ offset: Int, _ type: T.Type) -> T {
        T(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: T.self))
      }
      guard read(0, UInt32.self) == magic, read(4, UInt8.self) == version else { return nil }
      return MousePacket(
        buttons: read(5, UInt8.self),
        scroll: read(6, Int16.self),
        session: read(8, UInt32.self),
        seq: read(12, UInt32.self),
        x: Double(bitPattern: read(16, UInt64.self)),
        y: Double(bitPattern: read(24, UInt64.self))
      )
    }
  }
}
