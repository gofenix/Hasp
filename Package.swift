// swift-tools-version: 6.4
import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let localExclusions = ["AGENTS.md", "build"].filter {
    FileManager.default.fileExists(atPath: packageRoot.appendingPathComponent($0).path)
}

// Optional verification package. Hasp.xcodeproj remains the app build.
let package = Package(
    name: "HaspProofs",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(
            url: "https://github.com/gofenix/swim.git",
            revision: "cd9b1fa96db684fd5061f8023754d040e4f1768b"
        ),
    ],
    targets: [
        .target(
            name: "HaspSolar",
            path: ".",
            exclude: [
                "README.md", "Hasp.xcodeproj", "HaspTests", "Proofs/SolarTests",
                "docs", "packaging", "scripts", "website",
                "Hasp/AppModel.swift", "Hasp/Assets.xcassets", "Hasp/AudioServices.swift",
                "Hasp/BluetoothAndBattery.swift", "Hasp/GlobalHotKey.swift", "Hasp/Hasp.entitlements",
                "Hasp/HaspApp.swift", "Hasp/MenuBarCore.swift", "Hasp/MenuBarInteraction.swift",
                "Hasp/MenuBarVisibility.swift", "Hasp/PanelDismissMonitor.swift", "Hasp/PanelState.swift",
                "Hasp/PanelUI.swift", "Hasp/PanelView.swift", "Hasp/PermissionCenter.swift",
                "Hasp/SessionControls.swift", "Hasp/UpdateChecker.swift",
            ] + localExclusions,
            sources: ["Hasp/AppearanceAndSolar.swift", "Proofs/Support/SwitchTrace.swift"]
        ),
        .testTarget(
            name: "HaspSolarTests",
            dependencies: ["HaspSolar", .product(name: "Swim", package: "swim")],
            path: "Proofs/SolarTests",
            plugins: [.plugin(name: "SwimPlugin", package: "swim")]
        ),
    ]
)
