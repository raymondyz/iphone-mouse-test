// swift-tools-version:5.9
import PackageDescription

let package = Package(
  name: "PhoneMouseReceiver",
  platforms: [.macOS(.v13)],
  products: [
    .executable(name: "phone-mouse-receiver", targets: ["PhoneMouseReceiver"]),
  ],
  targets: [
    .executableTarget(name: "PhoneMouseReceiver"),
  ]
)
