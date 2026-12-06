// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TalkieDelegationKit",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "TalkieDelegationKit", targets: ["TalkieDelegationKit"]),
        .executable(name: "delegate", targets: ["delegate"]),
    ],
    targets: [
        .target(name: "TalkieDelegationKit"),
        .executableTarget(name: "delegate", dependencies: ["TalkieDelegationKit"]),
        .testTarget(name: "TalkieDelegationKitTests", dependencies: ["TalkieDelegationKit"]),
    ]
)
