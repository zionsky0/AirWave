// swift-tools-version: 5.10
import PackageDescription
import Foundation

let homebrewPrefix: String = {
    if FileManager.default.fileExists(atPath: "/opt/homebrew/opt/openssl@3/include") {
        return "/opt/homebrew"
    }
    return "/usr/local"
}()

let package = Package(
    name: "AirWave",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "AirWave", targets: ["AirWave"])
    ],
    targets: [
        .target(
            name: "CAirPlayCore",
            path: "Sources/CAirPlayCore",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                .headerSearchPath("dns_sd"),
                .headerSearchPath("llhttp"),
                .headerSearchPath("playfair"),
                .headerSearchPath("fairplay_v2"),
                .unsafeFlags([
                    "-I\(homebrewPrefix)/opt/openssl@3/include",
                    "-I\(homebrewPrefix)/opt/libplist/include",
                    "-DUXPLAY_HAVE_APPLE_P2P=1",
                    "-DPLIST_210=1",
                    "-Wno-deprecated-declarations",
                    "-Wno-shorten-64-to-32",
                    "-Wno-pointer-sign"
                ])
            ],
            linkerSettings: [
                .unsafeFlags([
                    "\(homebrewPrefix)/opt/openssl@3/lib/libcrypto.a",
                    "\(homebrewPrefix)/opt/libplist/lib/libplist-2.0.a"
                ])
            ]
        ),
        .executableTarget(
            name: "AirWave",
            dependencies: ["CAirPlayCore"],
            path: "Sources/AirWave",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "AirWaveTests",
            dependencies: ["AirWave", "CAirPlayCore"],
            path: "Tests/AirWaveTests"
        )
    ]
)
