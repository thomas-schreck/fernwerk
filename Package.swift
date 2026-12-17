// swift-tools-version: 6.2
import Foundation
import PackageDescription

// Command Line Tools without Xcode ship the swift-testing macro plugin in a
// folder the compiler does not search, so @Test fails with "plugin for module
// 'TestingMacros' not found". Only add it when the CLT are the
// active developer directory; with Xcode it is found automatically.
let developerDir =
    ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
    ?? (try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link")) ?? ""
let cltTestingPlugins = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testSettings: [SwiftSetting] =
    developerDir.contains("CommandLineTools") && FileManager.default.fileExists(atPath: cltTestingPlugins)
    ? [.unsafeFlags(["-plugin-path", cltTestingPlugins])] : []

let package = Package(
    name: "fernwerk",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "SFTPKit", targets: ["SFTPKit"]),
        .library(name: "FernwerkCore", targets: ["FernwerkCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.6.0"),
        // Updates for the app: checks the appcast, downloads, verifies and installs.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.0"),
    ],
    targets: [
        // SFTP v3 codec and client. Runs only inside the sandboxed worker
        // (plan 4.2), so it depends on nothing but Foundation.
        .target(name: "SFTPKit"),
        // Config, the name/path/symlink/display policies, ssh arguments, L10n.
        .target(name: "FernwerkCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        // The worker: sandbox and control channel. The only place where
        // SFTPKit runs.
        .target(name: "FernwerkWorker", dependencies: ["SFTPKit", "FernwerkCore"]),
        .executableTarget(name: "fernwerk-sftp", dependencies: ["FernwerkWorker"]),
        // fernwerkd's logic: config, mounts, policy, XPC services. Never
        // links SFTPKit: SFTP is parsed only in the worker.
        .target(name: "FernwerkDaemon", dependencies: ["FernwerkCore"]),
        .executableTarget(name: "fernwerkd", dependencies: ["FernwerkDaemon", "FernwerkCore"]),
        .executableTarget(
            name: "fernwerk",
            dependencies: ["FernwerkCore", .product(name: "ArgumentParser", package: "swift-argument-parser")]),
        // The app; the bundle names its executable "Fernwerk" (case-insensitive
        // file systems do not allow a target "Fernwerk" next to "fernwerk").
        .executableTarget(
            name: "FernwerkApp", dependencies: ["FernwerkCore", .product(name: "Sparkle", package: "Sparkle")],
            // `make app` puts Sparkle.framework into Contents/Frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        // Test helper only: the worker's sandbox with probes. Not bundled.
        .executableTarget(name: "fernwerk-probe", dependencies: ["FernwerkWorker", "FernwerkCore"]),
        // Test helper only: XPC identity tests (scripts/xpc-tests.sh).
        .executableTarget(name: "fernwerk-xpc-probe", dependencies: ["FernwerkCore"]),
        .testTarget(name: "SFTPKitTests", dependencies: ["SFTPKit"], swiftSettings: testSettings),
        .testTarget(name: "FernwerkCoreTests", dependencies: ["FernwerkCore"], swiftSettings: testSettings),
        .testTarget(
            name: "FernwerkDaemonTests", dependencies: ["FernwerkDaemon", "FernwerkCore"], swiftSettings: testSettings),
    ]
)
