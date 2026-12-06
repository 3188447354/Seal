// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SealOfficialSource",
    platforms: [.iOS("17.4"), .macOS(.v14)],
    products: [.library(name: "SealOfficialSource", targets: ["SealOfficialSource"])],
    targets: [
        .target(name: "SealOfficialSource"),
        .testTarget(name: "SealOfficialSourceTests", dependencies: ["SealOfficialSource"]),
    ]
)
