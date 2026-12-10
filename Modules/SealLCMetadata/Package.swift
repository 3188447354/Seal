// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "SealLCMetadata",
    platforms: [.iOS("17.4"), .macOS(.v13)],
    products: [.library(name: "SealLCMetadata", targets: ["SealLCMetadata"])],
    targets: [.target(name: "SealLCMetadata", publicHeadersPath: "include")]
)
