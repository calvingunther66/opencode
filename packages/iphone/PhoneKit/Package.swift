// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "PhoneKit",
  platforms: [.iOS(.v18), .macOS(.v15)],
  products: [.library(name: "PhoneKit", targets: ["PhoneKit"])],
  targets: [
    .target(name: "PhoneKit"),
    .testTarget(name: "PhoneKitTests", dependencies: ["PhoneKit"]),
  ]
)
