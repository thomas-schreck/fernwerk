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
    targets: [
        // SFTP v3 codec and client. Runs only inside the sandboxed worker
        // (plan 4.2), so it depends on nothing but Foundation.
        .target(name: "SFTPKit"),
        // Config, the name/path/symlink/display policies, ssh arguments, L10n.
        .target(name: "FernwerkCore"),
        .testTarget(name: "SFTPKitTests", dependencies: ["SFTPKit"], swiftSettings: testSettings),
        .testTarget(name: "FernwerkCoreTests", dependencies: ["FernwerkCore"], swiftSettings: testSettings),
    ]
)
