import Foundation

// Wire format shared with mac/Sources/PhoneMouseReceiver/Packet.swift. Keep the two in sync.
//
// One 32-byte UDP datagram per camera frame, plus one on every button change. Little-endian:
//    0  UInt32   magic 'PMSE'
//    4  UInt8    version
//    5  UInt8    buttons (bit 0 left, bit 1 right)
//    6  UInt16   reserved
//    8  UInt32   session id, random per app launch
//   12  UInt32   sequence number
//   16  Float64  cumulative x, in cursor points
//   24  Float64  cumulative y, in cursor points
//
// Positions are cumulative so a lost packet costs nothing: the receiver moves the cursor
// by the difference from the last packet it saw.
struct MousePacket {
  static let magic: UInt32 = 0x504D_5345
  static let version: UInt8 = 1
  static let size = 32

  var buttons: UInt8
  var session: UInt32
  var seq: UInt32
  var x: Double
  var y: Double

  func encode() -> Data {
    var data = Data(capacity: MousePacket.size)
    data.appendLittleEndian(MousePacket.magic)
    data.appendLittleEndian(MousePacket.version)
    data.appendLittleEndian(buttons)
    data.appendLittleEndian(UInt16(0))
    data.appendLittleEndian(session)
    data.appendLittleEndian(seq)
    data.appendLittleEndian(x.bitPattern)
    data.appendLittleEndian(y.bitPattern)
    return data
  }
}

extension Data {
  mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
    var little = value.littleEndian
    Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
  }
}
