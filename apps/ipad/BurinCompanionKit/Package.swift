// swift-tools-version:6.2
import PackageDescription

// The wire contract between the Burin IDE and the iPad companion. Both sides
// link this one package, so a message shape has one owner and no parallel
// encoder. The message types are Foundation only; the transport and the
// encrypted channel need Network and CryptoKit, so the link runs on Apple
// platforms.
let package = Package(
    name: "BurinCompanionKit",
    platforms: [.macOS(.v14), .iOS(.v26)],
    products: [
        .library(name: "BurinCompanionKit", targets: ["BurinCompanionKit"])
    ],
    targets: [
        .target(name: "BurinCompanionKit"),
        .testTarget(name: "BurinCompanionKitTests", dependencies: ["BurinCompanionKit"])
    ]
)
