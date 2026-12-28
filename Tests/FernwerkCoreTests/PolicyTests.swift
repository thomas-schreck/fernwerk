import Foundation
import Testing

@testable import FernwerkCore

@Suite struct NamePolicyTests {
    func rejection(_ name: String, dir: Bool = false) -> NamePolicy.Rejection? {
        if case .failure(let r) = NamePolicy.check(name, isDirectory: dir) { return r }
        return nil
    }

    @Test func acceptsOrdinaryNames() {
        for n in ["report.pdf", ".bashrc", "Ärger über Öl.txt", "a b", "日本語", "x.app"] {
            #expect(rejection(n) == nil, "\(n)")
        }
    }

    @Test func rejectsPathTricks() {
        #expect(rejection("") == .empty)
        #expect(rejection(".") == .dotOrDotDot)
        #expect(rejection("..") == .dotOrDotDot)
        #expect(rejection("a/b") == .slashOrNUL)
        #expect(rejection("a\0b") == .slashOrNUL)
        #expect(rejection(String(repeating: "a", count: 256)) == .tooLong)
        #expect(rejection(String(repeating: "ä", count: 128)) == .tooLong)  // 256 bytes
        if case .failure(let r) = NamePolicy.check([0x61, 0xFF, 0x62], isDirectory: false) {
            #expect(r == .invalidUTF8)
        } else {
            Issue.record("invalid UTF-8 accepted")
        }
    }

    @Test func rejectsControlAndSpoofingCharacters() {
        for n in ["a\nb", "a\u{1B}[31m", "a\u{7F}", "a\u{85}"] { #expect(rejection(n) == .controlCharacter, "\(n.debugDescription)") }
        for n in ["invoice\u{202E}fdp.app", "a\u{200B}b", "a\u{2066}b", "a\u{FEFF}", "a\u{061C}b", "a\u{200F}"] {
            #expect(rejection(n) == .bidiOrInvisible, "\(n.debugDescription)")
        }
    }

    /// By Unicode property, not by list (audit A9); an emoji keeps its
    /// presentation selector.
    @Test func rejectsInvisibleCharactersByProperty() {
        let invisible: [Unicode.Scalar] = [
            "\u{AD}", "\u{34F}", "\u{115F}", "\u{180E}", "\u{2028}", "\u{2029}", "\u{2062}", "\u{206B}",
            "\u{3164}", "\u{FFA0}", "\u{FFF9}", "\u{FE00}", "\u{E0041}", "\u{E0100}",
        ]
        for s in invisible {
            let n = "a" + String(s) + "b"
            #expect(rejection(n) == .bidiOrInvisible, "\(n.unicodeScalars.map { String($0.value, radix: 16) })")
        }
        #expect(rejection("a\u{FE0F}b") == .bidiOrInvisible)
        #expect(rejection("love \u{2764}\u{FE0F}.txt") == nil)
        #expect(rejection("Grüße 日本語 ½.txt") == nil)
        // Japanese variation sequences and the three tag flags are visible.
        #expect(rejection("\u{845B}\u{E0100}.txt") == nil)
        #expect(rejection("\u{8FBB}\u{FE00}") == nil)
        #expect(rejection("x\u{E0100}") == .bidiOrInvisible)
        let scotland = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}"
        #expect(rejection("Urlaub \(scotland).jpg") == nil)
        #expect(rejection("\u{1F3F4}\u{E0068}\u{E0069}\u{E007F}") == .bidiOrInvisible)  // hidden "hi"
        #expect(DisplayPolicy.sanitize("a\u{3164}b") == "a\\u{3164}b")
    }

    /// Letters APFS folds together and Foundation does not (audit A11).
    @Test func collisionKeyFollowsAPFS() {
        #expect(NamePolicy.collidingNames(["\u{1C80}", "\u{0412}"]) == ["\u{1C80}", "\u{0412}"])
        #expect(NamePolicy.collidingNames(["x\u{1C88}", "x\u{A64A}"]).count == 2)
    }

    @Test func packageDirectoriesOnly() {
        for n in [
            "Evil.app", "x.APP", "y.Bundle", "z.pkg", "w.mpkg", "p.prefPane", "k.kext", "q.plugin", "o.osax", "f.workflow",
            "s.saver", "t.scptd",
        ] {
            #expect(rejection(n, dir: true) == .package, "\(n)")
            #expect(rejection(n, dir: false) == nil, "\(n)")
        }
        #expect(rejection(".app", dir: true) == nil)
        #expect(rejection("app", dir: true) == nil)
    }

    @Test func collisionsHideEveryName() {
        let names = ["Report.pdf", "report.pdf", "other", "e\u{301}", "\u{E9}", "x"]
        #expect(NamePolicy.collidingNames(names) == ["Report.pdf", "report.pdf", "e\u{301}", "\u{E9}"])
        #expect(NamePolicy.collidingNames(["a", "b"]).isEmpty)
    }
}

@Suite struct PathPolicyTests {
    @Test func validPaths() throws {
        #expect(try PathPolicy.components(of: "") == [])
        #expect(try PathPolicy.components(of: "a") == ["a"])
        #expect(try PathPolicy.components(of: "a/b c/.d") == ["a", "b c", ".d"])
    }

    @Test func rejectedNotNormalized() {
        let cases: [(String, PathPolicy.Rejection)] = [
            ("/a", .absolute), ("a//b", .emptyComponent), ("a/", .emptyComponent), ("./a", .dotComponent),
            ("a/..", .dotComponent), ("a/../../etc", .dotComponent), ("a/\u{202E}b", .badName(.bidiOrInvisible)),
            ("a/b\0", .badName(.slashOrNUL)), (String(repeating: "a/", count: 2049), .tooLong),
        ]
        for (p, expected) in cases {
            #expect(throws: expected, "\(p.debugDescription)") { try PathPolicy.components(of: p) }
        }
    }

    @Test func roots() throws {
        #expect(try PathPolicy.validateRoot("/") == "/")
        #expect(try PathPolicy.validateRoot("/home/user") == "/home/user")
        #expect(throws: PathPolicy.Rejection.notAbsolute) { try PathPolicy.validateRoot("home") }
        #expect(throws: PathPolicy.Rejection.emptyComponent) { try PathPolicy.validateRoot("/home/") }
        #expect(throws: PathPolicy.Rejection.dotComponent) { try PathPolicy.validateRoot("/home/../etc") }
    }

    @Test func join() {
        #expect(PathPolicy.join(root: "/", []) == "/")
        #expect(PathPolicy.join(root: "/", ["a", "b"]) == "/a/b")
        #expect(PathPolicy.join(root: "/srv/data", []) == "/srv/data")
        #expect(PathPolicy.join(root: "/srv/data", ["x"]) == "/srv/data/x")
    }
}

@Suite struct SymlinkPolicyTests {
    let root = "/srv/data"

    func target(_ t: String, in parent: [String] = ["docs"]) -> String? {
        SymlinkPolicy.localTarget(t, linkParent: parent, root: root)
    }

    @Test func insideTheMountBecomesRelative() {
        #expect(target("notes.txt") == "notes.txt")
        #expect(target("./sub/x") == "sub/x")
        #expect(target("../other/x") == "../other/x")
        #expect(target("/srv/data/other/x") == "../other/x")
        #expect(target("/srv/data/docs/a") == "a")
        #expect(target("/srv/data") == "..")
        #expect(target("..") == "..")
        #expect(target(".") == ".")
        #expect(target("a/../b") == "b")
    }

    @Test func escapingTargetsAreNotShown() {
        #expect(target("/Users/alice/.zshrc") == nil)
        #expect(target("../../etc/passwd") == nil)
        #expect(target("../../../../.ssh/config") == nil)
        #expect(target("/srv/database/x") == nil)  // prefix of the root, but another folder
        #expect(target("/srv/data/../etc") == nil)
        #expect(target("/../srv/data/x") == nil)
        #expect(target("") == nil)
        #expect(target("a\0b") == nil)
        #expect(target(String(repeating: "a", count: 4097)) == nil)
        #expect(target("x/../..", in: []) == nil)
        #expect(target("a\u{202E}b") == nil)
        #expect(target("x\ny") == nil)
    }

    @Test func rootMount() {
        #expect(SymlinkPolicy.localTarget("/etc/hosts", linkParent: ["home"], root: "/") == "../etc/hosts")
        #expect(SymlinkPolicy.localTarget("../../x", linkParent: ["home"], root: "/") == nil)
    }
}

@Suite struct DisplayPolicyTests {
    @Test func escapesControlAndBidi() {
        #expect(DisplayPolicy.sanitize("ok") == "ok")
        #expect(DisplayPolicy.sanitize("a\u{1B}[2Jb") == "a\\x1B[2Jb")
        #expect(DisplayPolicy.sanitize("x\ny") == "x\\x0Ay")
        #expect(DisplayPolicy.sanitize("a\u{202E}b") == "a\\u{202E}b")
    }

    @Test func caps() {
        let s = DisplayPolicy.sanitize(String(repeating: "a", count: 1000))
        #expect(s.count == 301)
        #expect(s.hasSuffix("…"))
    }
}

@Suite struct SSHCommandTests {
    @Test func aliases() {
        for a in ["example-host", "lab-node1", "a.b_c", "X9"] { #expect(SSHCommand.isValidAlias(a), "\(a)") }
        for a in [
            "", "-oProxyCommand=x", "user@host", "host:22", "ssh://h", "a b", "a%h", ".hidden", "a/b", String(repeating: "a", count: 65),
        ] {
            #expect(!SSHCommand.isValidAlias(a), "\(a)")
        }
    }

    @Test func argumentsPinSecurityOptions() throws {
        let args = try #require(SSHCommand.sftpArguments(alias: "example-host"))
        #expect(args.first == "-T")
        #expect(Array(args.suffix(4)) == ["-s", "--", "example-host", "sftp"])
        let options = Set(args.indices.filter { args[$0] == "-o" }.map { args[$0 + 1] })
        for o in [
            "BatchMode=yes", "ControlMaster=no", "ControlPath=none", "StrictHostKeyChecking=yes", "UpdateHostKeys=no",
            "ForwardAgent=no", "ForwardX11=no", "ClearAllForwardings=yes", "PermitLocalCommand=no", "RemoteCommand=none",
            "RequestTTY=no", "Tunnel=no", "VerifyHostKeyDNS=no", "GSSAPIDelegateCredentials=no", "ProxyCommand=none",
            "ProxyJump=none",
        ] {
            #expect(options.contains(o), "\(o)")
        }
        #expect(SSHCommand.sftpArguments(alias: "-oProxyCommand=evil") == nil)
    }

    @Test func aliasCheck() {
        let viaHostName = "user alice\nhostname 192.0.2.10\nport 22\n"
        #expect(AliasCheck.isDefined(alias: "example-host", sshG: viaHostName, userConfig: ""))
        let unchanged = "user alice\nhostname example-hos\nport 22\n"
        #expect(!AliasCheck.isDefined(alias: "example-hos", sshG: unchanged, userConfig: "Host example-host\n  HostName 10.0.0.1\n"))
        let dnsHost = "user alice\nhostname server.example.org\nport 22\n"
        #expect(
            AliasCheck.isDefined(
                alias: "server.example.org", sshG: dnsHost, userConfig: "Host *\nUser x\nHost server.example.org other\n  User ts\n"))
        #expect(AliasCheck.isDefined(alias: "server.example.org", sshG: dnsHost, userConfig: "Host=server.example.org\n"))
        #expect(!AliasCheck.isDefined(alias: "server.example.org", sshG: dnsHost, userConfig: "HostName server.example.org\n"))
        #expect(SSHEffectiveConfig(sshGOutput: viaHostName).summary == "alice@192.0.2.10:22")
    }
}

@Suite struct SSHStderrTests {
    /// The server can send text that looks like ssh's own once the session
    /// is up. Compared without the label's text, which is translated.
    @Test func nothingIsLocalDuringTheSession() {
        for text in ["ssh: connect to host x port 22: Connection refused", "user@x: Permission denied (publickey)."] {
            let before = SSHStderr.Line(text, duringSession: false)
            let during = SSHStderr.Line(text, duringSession: true)
            #expect(before.isLocalClientLine && !during.isLocalClientLine, "\(text)")
            #expect(SSHStderr.display(before) == text)
            #expect(SSHStderr.display(during) != text && SSHStderr.display(during).hasSuffix(text))
        }
        #expect(SSHStderr.Line("Permission denied (publickey).", duringSession: false).isAuthenticationProblem)
        #expect(!SSHStderr.Line("Permission denied (publickey).", duringSession: true).isAuthenticationProblem)
        #expect(!SSHStderr.Line("motd", duringSession: false).isLocalClientLine)
    }
}

extension SymlinkPolicyTests {
    /// "/" after a prepend character is one Swift character; split by
    /// characters, "docs\u{0600}/.." stayed one component and the local
    /// link left the mount through a second link "docs\u{0600}" -> "."
    /// (audit A1).
    @Test func splitsAtBytesNotCharacters() {
        let root = "/home/u/mnt"
        #expect(SymlinkPolicy.localTarget("\(root)/docs\u{0600}/../Other/x", linkParent: [], root: root) == "Other/x")
        #expect(SymlinkPolicy.localTarget("\(root)/docs\u{0600}/../../x", linkParent: [], root: root) == nil)
        #expect(SymlinkPolicy.localTarget("docs\u{0600}/../../x", linkParent: [], root: root) == nil)
        #expect(SymlinkPolicy.localTarget("\(root)/a\u{1B}b", linkParent: [], root: root) == nil)
        #expect(PathPolicy.split("a\u{0600}/..", omittingEmpty: false) == ["a\u{0600}", ".."])
        // U+0600 is itself an invisible format character now (audit A9);
        // U+0D4E is a visible prepend letter with the same effect on "/".
        #expect(throws: PathPolicy.Rejection.dotComponent) { try PathPolicy.components(of: "a\u{0D4E}/..") }
    }
}
