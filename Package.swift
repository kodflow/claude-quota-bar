// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "claude-quota-bar",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "QuotaCore", targets: ["QuotaCore"]),
        .executable(name: "QuotaBar", targets: ["QuotaBar"]),
    ],
    targets: [
        // Swift pur, Foundation seulement : compile et se teste sous Linux.
        .target(name: "QuotaCore"),
        // Application de barre de menus : tout le code AppKit/SwiftUI est sous #if os(macOS).
        .executableTarget(name: "QuotaBar", dependencies: ["QuotaCore"]),
        .testTarget(name: "QuotaCoreTests", dependencies: ["QuotaCore"]),
    ]
)
