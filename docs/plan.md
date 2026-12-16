# Fernwerk — Implementation Plan

> Original plan as given by the owner on 2026-12-16, unchanged. Decisions
> and corrections made since are in `docs/decisions.md` and
> `docs/security-review.md`; where they differ, they win.

Fernwerk shows remote directories in the macOS Finder sidebar, reached over SSH/SFTP. It is a File Provider extension plus a small background process. No FUSE, no kernel extension, no bundled SSH implementation: every connection goes through the system /usr/bin/ssh, so ~/.ssh/config, ssh-agent (including Secure Enclave keys) and ~/.ssh/known_hosts behave exactly as they do in the terminal.

Sibling projects by the same author: lesewerk and hexwerk (GitHub). Fernwerk follows their conventions wherever a convention exists.

This document is the brief for the implementing agent. Read it fully before writing code. Sections marked SPIKE contain assumptions that must be verified first; each has a decision rule so you do not need to ask.

## 1. Decisions already made by the owner

| Topic | Decision |
|---|---|
| Name | Fernwerk (fernwerk for CLI, config dir, identifiers) |
| Config | ~/.config/fernwerk/, same format and conventions as lesewerk/hexwerk |
| SSH environment | Must honour ~/.ssh/config, ssh-agent / Secure Enclave keys, ~/.ssh/known_hosts. ProxyJump was not requested but comes for free and must not be blocked |
| Which servers | Only mounts listed in the Fernwerk config; each references a Host alias from ~/.ssh/config |
| Access | Read and write. Last writer wins, no conflict detection |
| Delete | Immediate and permanent. No trash |
| Remote change detection | When a folder is opened in Finder, and on manual refresh. No periodic polling |
| Local copies | Left to macOS (default File Provider eviction). No own cache limit |
| UI | Menu bar icon and a fernwerk CLI |
| Autostart | Yes, at login |
| Hidden files | No special handling. Enumerate dotfiles normally; Finder hides them by its own rule |
| Symlinks | Not followed. Shown as symlinks, never traversed by Fernwerk |
| Unix permissions | Not preserved from the Mac. See 6.4 for the one exception on overwrite |
| Main usage | Viewing logs and documents; copying large files (multi-GB) |
| macOS | Current release only: macOS 27, Xcode 27, Swift 6 language mode |
| Signing | Owner has a paid Apple Developer account (Developer ID) |
| Distribution | Open source on GitHub with a signed, notarized download |
| Testing | Integration tests against a real test server |
| Language | Code, comments, README, commit messages in English |

## 2. Non-goals for v1

- Conflict detection or merge, offline editing queues beyond what File Provider does itself
- Password or keyboard-interactive authentication (BatchMode only; keys and agent)
- Own SSH/crypto code, own key storage, own known_hosts file
- Periodic background polling, server-side watchers
- Auto-update (Sparkle), Mac App Store build, Homebrew cask
- Finder Sync badges, context menu actions, thumbnails generated server-side
- Windows/Linux, iOS

## 3. Architecture

```
 Finder / apps
      │  File Provider (system)
      ▼
┌──────────────────────────┐        XPC (Mach service,          ┌────────────────────────┐
│ FernwerkProvider.appex   │  name prefixed by app group ID)    │ fernwerkd              │
│ sandboxed, NO network    │ ─────────────────────────────────▶ │ unsandboxed LaunchAgent│
│ NSFileProviderReplicated │                                    │ reads ~/.config/fernwerk│
│ item DB (SQLite) in the  │ ◀──── progress / file handles ──── │ owns ssh subprocesses  │
│ app group container      │                                    │ speaks SFTP v3 on pipes│
└──────────────────────────┘                                    └───────────┬────────────┘
                                                                            │ stdin/stdout
        ┌───────────────┐   XPC   ┌──────────────┐                 /usr/bin/ssh -s <alias> sftp
        │ fernwerk (CLI)│ ───────▶│  fernwerkd   │                          │
        └───────────────┘         └──────────────┘                          ▼
        ┌───────────────┐   XPC          ▲                              remote sshd
        │ Fernwerk.app  │ ───────────────┘
        │ menu bar      │
        └───────────────┘
```

Why this shape:

- A File Provider extension must be sandboxed. Inside the sandbox it cannot read ~/.ssh, cannot reach the agent socket, and a child ssh would inherit the sandbox. So the extension does no SSH at all.
- fernwerkd runs unsandboxed with the user's real home and launchd environment. It spawns the system ssh with the sftp subsystem and speaks the SFTP binary protocol over the pipes. All SSH behaviour is delegated to OpenSSH.
- The extension has no network entitlement. Its only way out is the XPC connection to fernwerkd.
- Fernwerk stores no secrets: no keys, no passphrases, no host keys.

### 3.1 Targets

| Target | Kind | Sandbox | Role |
|---|---|---|---|
| SFTPKit | Swift package (library) | n/a | SFTP v3 codec and client over an abstract byte transport. No Apple-only APIs beyond Foundation |
| FernwerkCore | Swift package (library) | n/a | Config parsing, XPC protocol definitions, shared models, logging |
| fernwerkd | Executable inside the app bundle, LaunchAgent | no | Connection manager, SFTP sessions, XPC listener |
| FernwerkProvider | App extension (com.apple.fileprovider-nonui) | yes | File Provider implementation, item DB |
| Fernwerk | App, LSUIElement | no | Menu bar UI, registers agent and login item, domain management (see SPIKE S2) |
| fernwerk | CLI executable inside the app bundle | no | status / reload / refresh / doctor |

Identifiers (replace <prefix> with the bundle ID prefix used by lesewerk/hexwerk, TEAMID with the owner's Team ID):

- App group: TEAMID.<prefix>.fernwerk
- Mach service: TEAMID.<prefix>.fernwerk.xpc (must be a child of the app group ID, otherwise the sandbox denies the lookup)
- Logging subsystem: <prefix>.fernwerk, one category per target

## 4. Phase 0 — conventions and spikes (do this first, then stop and report)

### 4.1 Read the sibling projects

Clone or read lesewerk and hexwerk from the owner's GitHub account (ask for the owner name if gh repo list does not reveal it). Extract and write down in docs/conventions.md:

- config file name, format, parser, $XDG_CONFIG_HOME handling, error reporting style
- bundle ID prefix, Team ID handling, how the Xcode project is generated or maintained
- license, README structure, CI and release workflow, code style and lint setup
- CLI argument style, if either project has a CLI

Fernwerk adopts all of these. Fallback if a convention does not exist there: TOML config (config.toml), hand-written parser or the same dependency the siblings use, swift-argument-parser for the CLI, XcodeGen project.yml.

### 4.2 SPIKE S1 — sandboxed extension → LaunchAgent over XPC

Build a throwaway extension and agent. The agent is registered with SMAppService.agent(plistName:), its plist declares MachServices with the name from 3.1. The extension connects with NSXPCConnection(machServiceName:).

- Pass: a round-trip call works from inside the running File Provider extension, and launchd starts the agent on demand.
- Apple DTS describes exactly this setup as supported when the service name is prefixed by an app group the client is entitled to. If it still fails, fallback: the app obtains a connection to the extension via NSFileProviderServiceSource and hands over an anonymous NSXPCListenerEndpoint of the daemon.

### 4.3 SPIKE S2 — who may manage File Provider domains

Test whether fernwerkd (helper executable inside Fernwerk.app, same team, different executable than the app's main binary) can call NSFileProviderManager.add(_:), remove(_:), domains() and signalEnumerator(for:).

- If yes: fernwerkd manages domains. The menu bar app is an optional thin client.
- If no: collapse to a single process. The main executable of Fernwerk.app is the launchd agent (BundleProgram points at it, RunAtLoad true, MachServices set) and hosts both menu bar UI and the daemon logic. A manually launched second instance detects that it was not started by launchd, makes sure the agent is registered and running, then exits.

Record the outcome in docs/decisions.md. Everything below says "fernwerkd" for the process that owns SSH and domains, whichever form it takes.

### 4.4 SPIKE S3 — ssh from a LaunchAgent

From the agent, run /usr/bin/ssh -o BatchMode=yes -s <alias> sftp against the test host and complete the SFTP INIT/VERSION exchange.

- Verify SSH_AUTH_SOCK is present in the agent's environment and that a Secure Enclave backed key works, including any Touch ID prompt raised by the key agent.
- If the owner's agent socket comes from a shell profile and is therefore missing under launchd: document IdentityAgent in ~/.ssh/config as the supported fix and add an optional ssh_auth_sock config key as override. fernwerk doctor must detect this.
- Verify an unknown host key makes the connection fail cleanly (no prompt, no hang).

Stop after Phase 0 and report findings before continuing.

## 5. Configuration

Location: $XDG_CONFIG_HOME/fernwerk/ or ~/.config/fernwerk/. Format per 4.1. Shape (shown as TOML):

```toml
# Optional global settings
# ssh_auth_sock = "~/.some/agent.sock"   # only if IdentityAgent in ~/.ssh/config is not used
# ssh_path = "/usr/bin/ssh"

[[mount]]
name = "data"          # domain identifier and Finder name; [a-z0-9-]+, unique
host = "myserver"      # Host alias, passed verbatim to ssh. No user/port/key here
path = "/srv/data"     # remote root. Default: SFTP login directory
# label = "Data (lab)" # optional display name; default: name
# read_only = false
```

Rules:

- host is the only connection parameter. User, port, key, jump hosts and host key policy live in ~/.ssh/config. Reject values that start with - or contain whitespace.
- fernwerkd loads the config at start and on fernwerk reload. It watches the file with a DispatchSource and reloads on change, debounced.
- Reload reconciles domains: add new mounts, remove deleted ones, reconnect changed ones. Removing a mount removes its domain and its item DB.
- A config error never removes existing domains. It is reported in status, the menu and the log, and the last good config stays active.

## 6. SFTP layer (SFTPKit)

### 6.1 Transport

protocol ByteTransport with async read/write/close. Implementations:

- ProcessTransport: a Process with pipes. Used for ssh and for the local test server.
- In-memory transport for unit tests.

ssh invocation built by fernwerkd:

```
/usr/bin/ssh -o BatchMode=yes
             -o ControlMaster=auto -o ControlPath=<short dir>/%C -o ControlPersist=600
             -o ServerAliveInterval=15 -o ServerAliveCountMax=3
             -s -- <alias> sftp
```

- ControlPath directory must be short (Unix socket path limit ~104 bytes), mode 0700, e.g. ~/Library/Caches/fernwerk/cm/.
- Multiplexing means one authentication (one Touch ID prompt) per server, even with several SFTP sessions.
- Capture stderr and surface the last lines in errors and in doctor.
- User options in ~/.ssh/config win where they conflict, except BatchMode.

### 6.2 Protocol

Implement SFTP version 3 (draft-ietf-secsh-filexfer-02): INIT, OPEN, CLOSE, READ, WRITE, LSTAT, STAT, FSTAT, SETSTAT, FSETSTAT, OPENDIR, READDIR, REMOVE, MKDIR, RMDIR, REALPATH, RENAME, READLINK, plus STATUS, HANDLE, DATA, NAME, ATTRS replies. Use these OpenSSH extensions when the server advertises them, with a defined fallback when it does not:

| Extension | Use | Fallback |
|---|---|---|
| posix-rename@openssh.com | atomic replace on upload and rename | REMOVE target then RENAME |
| limits@openssh.com | max read/write length, max open handles | 32768-byte chunks |
| fsync@openssh.com | flush before the final rename | skip |
| statvfs@openssh.com | free space in status | omit |

Client design: an actor with a request-ID table, a single reader task, pipelined requests, typed errors (noSuchFile, permissionDenied, failure(message), connectionLost, protocolViolation). Strict length checks on every packet: reject packets above a sane maximum, never trust lengths from the server.

### 6.3 Sessions per server

- One control session for metadata (list, stat, mkdir, rename, remove). Always responsive.
- Up to 2 transfer sessions, each its own ssh -s sftp process over the shared ControlMaster, used for downloads and uploads. A multi-GB copy must not block listing.
- Idle sessions close after 10 minutes. Reconnect on demand with backoff (1 s, 2 s, 5 s, then fail the request with serverUnreachable).

### 6.4 Transfers

- Chunk size from limits@openssh.com, default 32 KiB. Keep up to 64 requests in flight. Stream between pipe and file handle; never hold a whole file in memory.
- Report progress (bytes done, total) at most 4 times per second. Support cancellation; on cancel close the remote handle and delete the temporary file.
- Upload: write to .<name>.fernwerk-<8 hex>.part in the target directory, fsync if available, then posix-rename onto the final name. When replacing an existing file, first copy its permission bits onto the temporary file with FSETSTAT, so replacing a file does not silently change its mode. New files get the server's default mode.
- If the temporary file cannot be created (directory not writable but file is), fall back to in-place write with TRUNC.
- Listings hide names matching .*.fernwerk-????????.part.
- Download: LSTAT before and after; if size or mtime changed during the transfer, fail with a retryable error rather than deliver a torn file.

## 7. fernwerkd XPC API

Defined in FernwerkCore as @objc protocols for NSXPCConnection, all methods async with reply blocks. All paths are mount-relative; the daemon joins them with the mount root and refuses anything that escapes it after normalisation.

```
ping() -> version
mounts() -> [MountStatus]            // name, label, host, state, lastError, freeBytes?
reload() -> ReloadResult
refresh(mount?)                      // manual refresh, see 8.5

list(mount, path) -> [Entry]         // name, type(file|dir|symlink|other), size, mtime, mode, linkTarget?
stat(mount, path) -> Entry
download(mount, path, to: FileHandle, transferID) -> Entry      // Entry as verified after transfer
upload(mount, from: FileHandle, toPath, replacing: Bool, transferID) -> Entry
mkdir(mount, path) -> Entry
rename(mount, from, to, overwrite: Bool) -> Entry
remove(mount, path, recursive: Bool)
cancel(transferID)
```

- File data crosses the process boundary as FileHandle objects, opened by the extension inside its own container. The daemon never needs access to the extension's container paths.
- Progress goes back through a callback interface exported by the client connection.
- Peer validation in both directions with setCodeSigningRequirement (same Team ID, Apple-anchored). Connections that fail it are rejected. The CLI and the menu bar app use the same service and the same check.
- The daemon logs every mutating call with mount and path at info level.

## 8. File Provider extension

Implements NSFileProviderReplicatedExtension. One domain per mount; the domain identifier is the mount name.

### 8.1 Item database

SQLite via the system libsqlite3 (no dependency unless the siblings already use one), one database per domain in the app group container, WAL mode.

```
items(id TEXT PRIMARY KEY,          -- UUID; rootContainer maps to path ""
      path TEXT UNIQUE NOT NULL,    -- mount-relative
      parent_id TEXT NOT NULL,
      type INTEGER, size INTEGER, mtime INTEGER, mode INTEGER, link_target TEXT,
      listed_at INTEGER)            -- for folders: last successful listing, else NULL
changes(anchor INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT, kind INTEGER)   -- update|delete
```

SFTP v3 exposes no inode, so identity is path-based: local renames and moves rewrite path for the item and its descendants in one transaction and keep the id. A rename done on the server appears as delete plus create. That is accepted.

### 8.2 Item mapping

- itemVersion: content version = "<mtime>-<size>", metadata version = "<mtime>-<size>-<mode>-<name>-<parent>".
- contentType: folder, symbolic link, or by filename extension, default .data.
- Capabilities: read, delete, rename, reparent for all; write for files; add-sub-items and content-enumerating for folders. Never allowsTrashing. With read_only = true: reading and enumerating only.
- fileSystemFlags from the mode bits of the remote user class (display only).
- Symlinks: item type symbolic link with symlinkTargetPath from READLINK. Read-only. Fernwerk never resolves or follows them.
- Types other than file, directory, symlink (sockets, devices, FIFOs) are not enumerated.
- Names that cannot exist on APFS, and name pairs that collide case-insensitively or after Unicode normalisation: enumerate the first, skip the rest, log a warning once per folder. Document this limitation.

### 8.3 Enumeration and sync anchors

- enumerateItems for a folder: list through the daemon, upsert into items, set listed_at, return items. Page if a folder has more than a few thousand entries.
- Working set enumerator: enumerateItems returns nothing; enumerateChanges(from:) replays rows from changes after the given anchor. currentSyncAnchor is the highest anchor. If an anchor is older than what the log retains, return NSFileProviderError(.syncAnchorExpired).
- Folder enumerators answer enumerateChanges from the same log, filtered by parent.
- Trim the changes table to the last 50 000 rows.

### 8.4 Refresh when a folder is opened

No timers. A folder is re-listed when the system shows interest in it:

- When the system creates an enumerator for a folder, or asks it for changes, schedule a background re-list of that folder, throttled to once per 5 seconds per folder.
- Diff the fresh listing against items: write update and delete rows to changes, update items.
- If anything changed, call signalEnumerator for the working set and that folder.

Verify in milestone M3 that the system really creates or queries an enumerator when the user re-enters a folder that was already enumerated. If it does not, use these triggers instead, same throttle: item(for:) requests for a folder, and materializedItemsDidChange. The acceptance test in M3 decides.

### 8.5 Manual refresh

fernwerk refresh [mount] and the menu item re-list every folder with a non-NULL listed_at in that domain (breadth-first, concurrency 4), then signal the working set. The refresh request reaches the extension through signalEnumerator(for: .workingSet) plus a "refresh requested" generation counter in the app group UserDefaults, which the working set enumerator checks.

### 8.6 Content and mutations

- fetchContents: create a file in NSFileProviderManager.temporaryDirectoryURL(), pass a write handle to download, wire Progress (total, completed, cancellation handler → cancel).
- createItem: folder → mkdir; file → upload (a nil URL means an empty file); symlink or alias → fail with .cannotSynchronize equivalent, excluded from sync. If the name already exists remotely and options does not contain .mayAlreadyExist, return NSFileProviderError(.filenameCollision).
- modifyItem: rename/reparent → rename and DB path rewrite; contents → upload with replacing: true. Ignore baseVersion (last writer wins). Metadata-only changes that Fernwerk does not store (tags, Finder info, dates, extended attributes) are acknowledged and dropped: return the item with an empty set of remaining fields.
- deleteItem: remove, recursive when the system asks for it. "Not found" counts as success. Remove rows for the item and its descendants.
- Every completion handler is called exactly once, also on cancellation.

### 8.7 Partial reads (milestone M6)

Adopt NSFileProviderPartialContentFetching so that Quick Look and apps can read ranges of large logs without downloading the whole file. Map the requested range to SFTP READ calls; align ranges as the API requires.

### 8.8 Error mapping

| Source | File Provider error |
|---|---|
| noSuchFile | .noSuchItem |
| permissionDenied | NSFileWriteNoPermissionError / NSFileReadNoPermissionError |
| daemon not reachable, ssh exit, timeout | .serverUnreachable |
| auth failed, host key unknown or changed | .notAuthenticated with the ssh stderr line in the log |
| disk full / quota | .insufficientQuota |
| name exists | .filenameCollision |

Authentication and host key failures must be visible: status, menu bar and doctor show the exact ssh message, for example the host key mismatch warning. Fernwerk never offers to accept or replace a host key. The user fixes that in the terminal.

## 9. CLI and menu bar

### 9.1 fernwerk

Lives in Fernwerk.app/Contents/MacOS/. fernwerk install-cli symlinks it into ~/.local/bin (or the location the siblings use).

```
fernwerk status [--json]      mounts, connection state, last error, active transfers
fernwerk reload               re-read config, reconcile domains
fernwerk refresh [mount]      manual refresh (8.5)
fernwerk doctor [mount]       checks: config valid, agent registered, extension enabled,
                              SSH_AUTH_SOCK / IdentityAgent, `ssh -o BatchMode=yes <alias> true`,
                              sftp subsystem, root path exists and is listable
fernwerk open [mount]         reveal the mount in Finder
fernwerk log [-f]             wrapper around `log stream/show` with the right predicate
fernwerk version
```

Exit codes: 0 ok, 1 runtime error, 2 usage error, 3 daemon unreachable.

### 9.2 Menu bar app

SwiftUI MenuBarExtra, menu style, no settings window. Per mount: state dot, label, last error, "Open in Finder", "Refresh". Global: active transfers with progress, "Reload config", "Open config folder", "Run doctor" (opens Terminal with the command), "Start at login" toggle, "Quit".

On first launch: register the agent (SMAppService.agent) and the login item (SMAppService.mainApp), create an example config if none exists, and show which system settings the user must enable (the extension under Login Items & Extensions).

## 10. Security requirements

- Extension: sandbox on, no network entitlements, only the app group.
- All executables: hardened runtime, no disable-library-validation, no get-task-allow in release builds.
- XPC peer validation by code signing requirement in both directions (section 7).
- ssh is always invoked with an argument array, never through a shell. The alias is validated (5) and preceded by --.
- Remote names are untrusted: reject /, NUL, . and .. as entry names; normalise and confine every path to the mount root; cap listing sizes and packet sizes.
- No credentials or host keys are stored, logged, or sent over XPC.
- Logs use os.Logger with private redaction for remote paths and file names by default.
- Write a short SECURITY.md with threat model: malicious server, malicious local process trying to use the Mach service, compromised extension.

## 11. Testing

- Unit (SFTPKit, FernwerkCore): packet codec round-trips and malformed input, config parsing, path confinement, item DB diffing and anchors.
- Local integration, no network: run /usr/libexec/sftp-server as a child process on ProcessTransport. It speaks SFTP on stdin/stdout, so the full client can be tested on any Mac and in CI. Cover: listing large folders, pipelined transfer of a 1 GiB sparse file with checksum, cancel, atomic replace, rename fallbacks.
- Homelab integration: enabled only when FERNWERK_TEST_HOST (ssh alias) and FERNWERK_TEST_PATH are set. Tests create <path>/fernwerk-test-<uuid>/, work only inside it and delete only it. Cover: real ssh invocation, ControlMaster reuse, reconnect after killing the ssh process, 5 GiB upload and download with checksum.
- End-to-end (manual checklist in docs/testing.md, scripted where possible with fileproviderctl): browse, open, copy in, copy out, rename, move, delete, refresh on reopen, network loss during transfer, sleep/wake, config reload.

Never run tests against any mount other than the test host and path.

## 12. Build and release

- Project setup, lint and CI follow lesewerk/hexwerk (4.1).
- Release build: Developer ID Application signing, hardened runtime, notarytool, staple, DMG. Version from the git tag.
- GitHub Actions: on pull request run unit and local integration tests on a macOS 27 runner; on tag v* build, sign, notarize and attach the DMG to a GitHub release. Document the required secrets (certificate, notary API key) in docs/release.md. Never commit signing material.
- README: what it is, requirements, install, config example, SSH prerequisites (key in agent, host in known_hosts), troubleshooting with fernwerk doctor, limitations (section 2 and 8.2), uninstall (remove domains, unregister agent).

## 13. Milestones

Commit per milestone at least. Each milestone ends with its acceptance check passing.

| # | Scope | Acceptance |
|---|---|---|
| M0 | Phase 0: conventions, spikes S1–S3 | docs/conventions.md and docs/decisions.md written; report to owner; stop |
| M1 | SFTPKit with ProcessTransport | Unit and local integration tests green, including the 1 GiB pipelined transfer |
| M2 | fernwerkd, config, XPC API, CLI status/reload/doctor | fernwerk doctor passes against the test host; killing ssh recovers on next call |
| M3 | Extension read-only: domains, item DB, enumeration, fetchContents, refresh on open and manual | Mount appears in Finder; a 5 GiB file copies out with progress and can be cancelled; a file created on the server appears within 5 s after re-entering its folder, with no timer running |
| M4 | Write path: create, modify, rename, move, delete | Copy in 5 GiB, checksum matches; replacing a file keeps its mode; interrupted upload leaves no partial target |
| M5 | Menu bar app, login item, first-run flow, CLI complete | Fresh user account: install, write config, mount works after logout/login without opening the app |
| M6 | Partial content fetching, performance pass | Quick Look on the tail of a 2 GiB log does not download the whole file; throughput within 20 % of sftp CLI on the same link |
| M7 | Release pipeline, README, SECURITY.md | Tagged build produces a notarized DMG that passes spctl --assess on a clean Mac |

## 14. Inputs needed from the owner

- GitHub owner/URLs of lesewerk and hexwerk (if not discoverable)
- Apple Team ID
- Test host: ssh alias and a writable path, exported as FERNWERK_TEST_HOST / FERNWERK_TEST_PATH
- License, if the siblings do not settle it

## 15. Working rules for the implementing agent

- Do Phase 0 first and stop for review. After that, proceed milestone by milestone.
- When a spike or acceptance check contradicts this plan, follow the decision rule given here; if there is none, record the finding in docs/decisions.md, pick the simpler option, and flag it in the milestone report.
- Do not add dependencies beyond those named here or used by the sibling projects.
- Do not change files under ~/.ssh or ~/.config on the owner's machine other than creating an example Fernwerk config when none exists.
- Do not connect to any host other than the test host.
