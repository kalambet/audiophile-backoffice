// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MusicImport",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "MusicImport", targets: ["MusicImport"]),
        .executable(name: "MusicImportPilot", targets: ["MusicImportPilot"])
    ],
    targets: [
        .target(name: "MusicImportCore", path: "MusicImport",
                exclude: ["App", "AppIcon.icon", "Info.plist", "MusicImport.entitlements"]),
        .executableTarget(name: "MusicImport", dependencies: ["MusicImportCore"], path: "MusicImport/App",
                          exclude: ["Assets.xcassets"]),
        .executableTarget(name: "MusicImportPilot", dependencies: ["MusicImportCore"], path: "MusicImportTests")
    ]
)
