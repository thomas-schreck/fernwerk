import Foundation
import Testing

@testable import FernwerkCore

@Suite struct ConfigTests {
    func parse(_ json: String) throws(ConfigError) -> Settings {
        try ConfigParser.parse(Data(json.utf8))
    }

    func error(_ json: String) -> String? {
        do {
            _ = try parse(json)
            return nil
        } catch {
            return error.description
        }
    }

    @Test func validConfig() throws {
        let s = try parse(
            #"{"mounts":[{"name":"data","host":"example-host","path":"/home/user/data","label":"Data (lab)","read_only":true},{"name":"logs","host":"logs-host"}]}"#
        )
        #expect(s.mounts.count == 2)
        #expect(s.mounts[0] == Mount(name: "data", host: "example-host", path: "/home/user/data", label: "Data (lab)", readOnly: true))
        #expect(s.mounts[1].path == nil)
        #expect(s.mounts[1].readOnly == false)
        #expect(s.mounts[1].displayName == "logs")
    }

    @Test func unknownKeysAreErrors() {
        #expect(error(#"{"mounts":[],"ssh_path":"/tmp/evil"}"#) != nil)
        #expect(error(#"{"mounts":[{"name":"a","host":"h","readonly":true}]}"#) != nil)  // typo of read_only
        #expect(error(#"{"mounts":[{"name":"a","host":"h","ssh_auth_sock":"/x"}]}"#) != nil)
    }

    @Test func rejectsBadValues() {
        let bad = [
            #"[]"#, #"{"mounts":{}}"#, #"{"mounts":[1]}"#, "not json",
            #"{"mounts":[{"name":"A","host":"h"}]}"#, #"{"mounts":[{"name":"-a","host":"h"}]}"#,
            #"{"mounts":[{"name":"a","host":"-oProxyCommand=x"}]}"#, #"{"mounts":[{"name":"a","host":"u@h"}]}"#,
            #"{"mounts":[{"name":"a","host":"h","path":"rel"}]}"#, #"{"mounts":[{"name":"a","host":"h","path":"/a/../b"}]}"#,
            #"{"mounts":[{"name":"a","host":"h","read_only":1}]}"#, #"{"mounts":[{"name":"a","host":"h","label":"x\u001b[2J"}]}"#,
            #"{"mounts":[{"name":"a","host":"h"},{"name":"a","host":"g"}]}"#,
        ]
        for json in bad { #expect(error(json) != nil, "\(json)") }
    }

    @Test func limits() {
        let many = (0 ..< 33).map { #"{"name":"m\#($0)","host":"h"}"# }.joined(separator: ",")
        #expect(error(#"{"mounts":[\#(many)]}"#) != nil)
        let big = String(repeating: " ", count: 64 * 1024) + #"{"mounts":[]}"#
        #expect(error(big) != nil)
    }

    @Test func deepNestingFailsCleanly() {
        let depth = 32 * 1024 - 8
        #expect(error(String(repeating: "[", count: depth) + String(repeating: "]", count: depth)) != nil)
        #expect(error(#"{"mounts":"# + String(repeating: "[", count: depth) + String(repeating: "]", count: depth) + "}") != nil)
    }

    @Test func configLocation() {
        #expect(FernwerkPaths.settingsFile(environment: ["XDG_CONFIG_HOME": "/x"]).path == "/x/fernwerk/settings.json")
        #expect(FernwerkPaths.settingsFile(environment: ["XDG_CONFIG_HOME": ""]).path.hasSuffix("/.config/fernwerk/settings.json"))
    }

    /// A FIFO or a link to a device must not block the daemon (audit B11).
    @Test func readsOnlyRegularFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        #expect(try ConfigParser.readFile(file) == nil)

        #expect(mkfifo(file.path, 0o600) == 0)
        #expect(throws: ConfigError.self) { try ConfigParser.readFile(file) }
        try FileManager.default.removeItem(at: file)

        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "/dev/zero")
        #expect(throws: ConfigError.self) { try ConfigParser.readFile(file) }
        try FileManager.default.removeItem(at: file)

        try Data(count: ConfigParser.maxBytes + 1).write(to: file)
        #expect(throws: ConfigError.self) { try ConfigParser.readFile(file) }
        try Data(#"{"mounts":[]}"#.utf8).write(to: file)
        #expect(try ConfigParser.readFile(file) == Data(#"{"mounts":[]}"#.utf8))
    }
}
