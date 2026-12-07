// swift-tools-version:5.3
import PackageDescription

let package = Package(
    name: "ASATools",
    platforms: [
        .iOS(.v12),
        .macOS(.v10_13)
    ],
    products: [.library(name: "ASATools", targets: ["ASATools"])],
    targets: [.target(name: "ASATools", path: "ASATools", resources: [.copy("../ASATools/PrivacyInfo.xcprivacy")])],
    swiftLanguageVersions: [.v5]
)
