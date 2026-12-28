# Fernwerk — Implementation Plan, version 2

Version 2, 2026-12-16. Replaces the original plan (git history, commit
`8a5e5b0`). It folds in Phase 0 (`docs/conventions.md`,
`docs/decisions.md` D1 to D15) and both security reviews
(`docs/security-review.md`, `docs/security-review-independent.md`).
References like (D4) or (F3, A5) point there for the reasoning.

Fernwerk shows remote directories in the macOS Finder sidebar, reached over
SFTP. It is a File Provider extension, a background daemon and one sandboxed
SFTP worker per mount. No FUSE, no kernel extension, no SSH or crypto code of
its own: every connection goes through the system `/usr/bin/ssh`, so
`~/.ssh/config`, the ssh-agent (including Secure Enclave keys) and
`~/.ssh/known_hosts` work as in the terminal, except for the few options
Fernwerk pins for safety (section 6).

**The overriding requirement is security.** When a rule here and
convenience or performance conflict, the rule wins. When an implementation
detail is not covered, choose the option with less privilege and less
attack surface, record it in `docs/decisions.md` and flag it in the
milestone report.

## Changes from version 1

- SFTP is parsed in a sandboxed worker process per mount, never in the
  unsandboxed daemon (F1, D11).
- No ControlMaster; one ssh process per mount (D12).
- Pinned ssh options; no `ssh_path` or `ssh_auth_sock` keys; strict alias
  check (F2, A10).
- Symlinks escaping the mount are not shown; others get relative targets
  (F3, D11).
- Server-side races: `CREAT|EXCL` temporary files with mode 0600, no
  in-place fallback, client-side recursive delete that never follows
  symlinks, deletes only of content the user has seen (F4, A4, A5).
- Two XPC services with per-role rights and pinned identifiers including the
  Developer ID certificate; policy enforced in the daemon (F5, A2).
- Quarantine on every downloaded file as an acceptance criterion; no local
  executable bit on files; package directories and spoofing names hidden
  (F6, A6, A7, A8, D13).
- Concrete limits and timeouts (F7).
- New hosts are activated only by an explicit reload (D14).
- Config is JSON (D2); no Xcode project (D1); German translation (D8).
- Every Fernwerk build is signed with the Developer ID; there is no ad-hoc
  build mode (section 13).

## 1. Owner decisions

| Topic | Decision |
|---|---|
| Name | Fernwerk (`fernwerk` for CLI, config dir, identifiers) |
| Config | `$XDG_CONFIG_HOME/fernwerk/settings.json`, else `~/.config/fernwerk/settings.json`, JSON (D2) |
| SSH | `~/.ssh/config`, ssh-agent and `known_hosts` are used through `/usr/bin/ssh`; Fernwerk pins security options (section 6). ProxyJump works |
| Servers | Only mounts listed in the config; each names a `Host` alias of `~/.ssh/config` |
| Access | Read and write. Last writer wins for writes, no conflict detection |
| Delete | Immediate and permanent, no trash; only content the user has seen (9.7) |
| Remote changes | Detected when a folder is opened and on manual refresh. No polling |
| Local copies | Left to macOS (File Provider eviction) |
| UI | Menu bar app and `fernwerk` CLI, German translation (D8) |
| Autostart | Yes, at login |
| Hidden files | Dotfiles enumerated normally |
| Symlinks | Shown only if their target stays inside the mount, with a relative target (9.3) |
| Packages | `.app` and other package directories are not shown (D13) |
| Unix permissions | Not taken from the Mac; replacing keeps the mode under the rules of 7.6 |
| Main usage | Viewing logs and documents; copying large files (multi-GB) |
| macOS | 27 only; Swift 6 language mode; Command Line Tools, no Xcode (D1, D7) |
| Signing | Developer ID, Team `BZ2FAUGS9B` |
| Distribution | Open source on GitHub, signed and notarized download |
| Updates | Sparkle, as in hexwerk and lesewerk (owner decision 2026-12-17, D24) |
| Testing | Integration tests against `FERNWERK_TEST_HOST`, as app tests (D10) |
| Language | Code, comments, docs, commits in English |
| Process | Direct commits on `main` until v0.1, then issues and pull requests (D9) |

## 2. Non-goals for v1

- Conflict detection or merge, offline queues beyond File Provider's own
- Password or keyboard-interactive authentication (BatchMode only)
- Own SSH or crypto code, key storage, known_hosts handling
- Polling, server-side watchers
- Mac App Store, Homebrew (Sparkle updates were added later, D24)
- Finder Sync badges, context menus, server-side thumbnails
- Starting applications from a mount (package directories are hidden)
- Windows, Linux, iOS

## 3. Threat model

### 3.1 Assets

1. The user's SSH access to every host in `~/.ssh/config` through the
   ssh-agent. Fernwerk must never become a path from one server to another
   host, and must not lower the bar Touch ID confirmation sets.
2. Integrity of the Mac: files outside the domains, code execution.
3. Integrity and confidentiality of the user's files on the servers,
   including those outside the mount root.
4. The Developer ID signing key (trust in all three apps of the team).
5. Availability: Finder must not hang.

### 3.2 Attackers

| # | Attacker | Main defence |
|---|---|---|
| T1 | Malicious or compromised server sending arbitrary SFTP replies | Sandboxed worker per mount (4.2), validation in the daemon, limits (7.3) |
| T2 | Other users on a shared server with write access to a mounted directory (symlinks, swaps, names, content) | 7.6, 7.7, 9.3, 9.4, quarantine (9.5) |
| T3 | Malicious file contents and names opened by the user on the Mac | Quarantine, no local exec bit, hidden packages, name policy (9.4, 9.5) |
| T4 | Local processes trying to use the daemon's Mach services | Pinned code signing requirements, per-role services (8.1) |
| T5 | A compromised client: extension, menu bar app, CLI, or a sibling app of the same team | Per-role rights, policy in the daemon, identifier pinning (8) |
| T6 | Same-user malware without a team signature | Out of scope for the agent itself, but Fernwerk adds no bearer channel: no ControlMaster socket (D12), no agent forwarding (6.2) |
| T7 | Network attacker | OpenSSH host keys with `StrictHostKeyChecking=yes` (6.2) |
| T8 | Supply chain and CI: malicious pull request, compromised action, key theft | Section 13 |

Out of scope: root on the Mac, a compromised OpenSSH or macOS, malware that
already runs unsandboxed as the user and uses the agent socket directly.

### 3.3 Residual risks (documented in SECURITY.md)

- SFTP v3 has no `O_NOFOLLOW`/`openat`: the server follows symlinks in
  intermediate path components. A co-user who can swap a directory for a
  symlink between two Fernwerk requests can redirect one request. Fernwerk
  narrows the window (7.6, 7.7) but cannot close it.
- A compromised worker controls its own mount's SFTP channel, so it can do
  anything the user's account can do on that one server. It cannot reach the
  Mac or other hosts.
- A compromised extension can use every mount within the daemon's policy
  (mount roots, read-only, delete rules). One extension process may serve
  all domains, so binding a connection to one domain is not enforceable.
- Remote files are cached locally (FileVault recommended; Time Machine
  includes them).
- Homoglyph names are not detected.

## 4. Architecture

```
 Finder / apps
     │ File Provider (system)
     ▼
┌─────────────────────────┐  XPC "files" service     ┌──────────────────────────┐
│ FernwerkProvider.appex  │ ───────────────────────▶ │ fernwerkd (LaunchAgent)  │
│ sandbox, no network,    │ ◀── file handles,        │ unsandboxed, no SFTP     │
│ item DB in app group    │     progress             │ parsing: config, policy, │
└─────────────────────────┘                          │ spawns ssh and workers   │
┌───────────────┐ XPC "control" service              │                          │
│ Fernwerk.app  │ ─────────────────────────────────▶ │                          │
│ fernwerk CLI  │                                    └──┬──────────┬────────────┘
└───────────────┘                    control socket +   │          │ spawns
                                     fd passing         │          ▼
                                 ┌──────────────────────▼──┐   /usr/bin/ssh -s -- <alias> sftp
                                 │ fernwerk-sftp (1/mount) │◀── stdin/stdout of ssh ──┐
                                 │ sandbox_init(deny       │                          │
                                 │ default), SFTP v3       │                    remote sshd
                                 └─────────────────────────┘
```

### 4.1 Processes and privileges

| Process | Identifier | Sandbox | Entitlements | Role |
|---|---|---|---|---|
| Fernwerk.app (menu bar) | `de.schreck-thomas.fernwerk` | no | none | UI, registers agent and login item, first run |
| fernwerkd | `de.schreck-thomas.fernwerk.daemon` | no | app group | Config, domains, policy, path confinement, spawns ssh and workers |
| fernwerk-sftp | `de.schreck-thomas.fernwerk.sftp` | `sandbox_init` with `(deny default)` | none | SFTP v3 for one mount |
| FernwerkProvider.appex | `de.schreck-thomas.fernwerk.provider` | App Sandbox | app group only | File Provider, item DB |
| fernwerk (CLI) | `de.schreck-thomas.fernwerk.cli` | no | none | status, reload, refresh, doctor, open, log |

- App group `BZ2FAUGS9B.de.schreck-thomas.fernwerk`, used by Fernwerk only,
  never shared with lesewerk or hexwerk.
- All executables: hardened runtime, library validation on, no
  `get-task-allow`, no other exceptions.
- Fernwerk stores no secrets.

### 4.2 The SFTP worker

- fernwerkd spawns one `fernwerk-sftp` per active mount and one ssh process
  for it. The worker inherits fd 3 (ssh stdout), fd 4 (ssh stdin) and fd 5
  (a Unix socketpair to fernwerkd). fernwerkd closes its copies of the ssh
  pipes: it never sees SFTP bytes. fernwerkd keeps ssh's stderr.
- Before reading any input the worker calls `sandbox_init` with a profile
  as hexwerk's `Sandbox` (`(deny default)`, `sysctl-read` without
  `kern.proc*`, `deny process-info*`, `deny iokit-get-properties`), no file,
  network, mach-lookup or process rights. Probe tests check each denial
  (hexwerk `SandboxTests` as the model).
- Control messages on fd 5 are length-prefixed binary frames (≤ 1 MiB),
  decoded with the same strict rules as SFTP. For a transfer fernwerkd
  passes the extension's file descriptor to the worker with `SCM_RIGHTS`
  (V3; fallback: fernwerkd relays the data and checks offsets and sizes).
- **fernwerkd validates every worker reply again** (names, types, sizes,
  counts, limits of 7.3) before anything reaches the extension or a UI.
- Worker exit or crash: fernwerkd kills the ssh process, fails pending
  requests with `serverUnreachable`, reconnects on the next request.

### 4.3 Targets (Swift package, `make app` assembles the bundle)

| Target | Kind | Contents |
|---|---|---|
| SFTPKit | library | SFTP v3 codec and client over `ByteTransport`; scheduler; transfer and delete algorithms. Foundation only |
| FernwerkCore | library | Config, name/path/symlink policies, display sanitizing, XPC protocols and value types, L10n, logging |
| fernwerk-sftp | executable | Worker: sandbox, control channel, SFTPKit |
| fernwerkd | executable | Daemon |
| FernwerkProvider | executable, `-application-extension`, entry `_NSExtensionMain` | Extension (D1) |
| Fernwerk | executable | Menu bar app |
| fernwerk | executable | CLI (swift-argument-parser) |

Bundle layout: `Contents/MacOS/{Fernwerk,fernwerkd,fernwerk-sftp,fernwerk}`,
`Contents/PlugIns/FernwerkProvider.appex`,
`Contents/Library/LaunchAgents/de.schreck-thomas.fernwerk.daemon.plist`
(`BundleProgram`, `MachServices` for both services of 8.1).

Logging subsystem `de.schreck-thomas.fernwerk`, one category per target.

## 5. Configuration

`$XDG_CONFIG_HOME/fernwerk/settings.json` or
`~/.config/fernwerk/settings.json`, decoded with `JSONDecoder`:

```json
{
  "mounts": [
    { "name": "data", "host": "example-host", "path": "/home/user/data",
      "label": "Data (lab)", "read_only": false }
  ]
}
```

- `name`: `^[a-z0-9][a-z0-9-]{0,31}$`, unique; domain identifier and item DB
  file name. `label`: optional display name (≤ 64 characters, display
  policy of 10.3). `path`: absolute, normalized, policy of 8.3; default the
  SFTP login directory. `read_only`: default false.
- `host` (alias): `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`. At load fernwerkd runs
  `/usr/bin/ssh -G -- <alias>` (local, no connection) and rejects the alias
  when the reported `hostname` equals the alias and the alias does not
  appear literally in a `Host` line of `~/.ssh/config`: a typo must not fall
  through to DNS (A10). Status shows the effective `user@hostname:port`.
- Limits: file ≤ 64 KiB, ≤ 32 mounts. Unknown keys are errors (a typo must
  not silently drop `read_only`).
- No `ssh_path`, no `ssh_auth_sock` (F2, independent review L1): ssh is
  always `/usr/bin/ssh`, the agent comes from the launchd environment or
  `IdentityAgent` in `~/.ssh/config` (S3).
- Load at start; watch with a DispatchSource, debounced 1 s. Changes apply
  automatically **except a new mount or a changed `host`**, which wait for
  `fernwerk reload` or "Reload config" in the menu; status shows "pending:
  reload to activate" (D14). Removing a mount applies automatically.
- Removing a mount: `NSFileProviderManager.remove(_:mode:
  .preserveDirtyUserData)`, report preserved data, delete its item DB.
- A config error never removes domains; it is shown in status, menu and log,
  and the last good config stays active.
- First run creates an example config only if none exists. Fernwerk never
  writes to `~/.ssh` or elsewhere in `~/.config`.

## 6. SSH

### 6.1 Invocation

Built by fernwerkd as an argument array (never a shell), environment from
launchd:

```
/usr/bin/ssh -T
  -o BatchMode=yes
  -o ControlMaster=no -o ControlPath=none
  -o StrictHostKeyChecking=yes -o VerifyHostKeyDNS=no -o UpdateHostKeys=no
  -o ForwardAgent=no -o GSSAPIDelegateCredentials=no
  -o ForwardX11=no -o ForwardX11Trusted=no
  -o ClearAllForwardings=yes -o Tunnel=no
  -o PermitLocalCommand=no -o RemoteCommand=none -o RequestTTY=no
  -o ProxyCommand=none -o ProxyJump=none
  -o ServerAliveInterval=15 -o ServerAliveCountMax=3
  -o ConnectTimeout=20 -o LogLevel=ERROR
  -s -- <alias> sftp
```

### 6.2 Option precedence

ssh uses the first value it sees and command-line options come first, so
the options above always win (D6). Everything else comes from
`~/.ssh/config`: User, HostName, Port, IdentityFile, IdentityAgent,
ProxyJump, ciphers, known_hosts files. `fernwerk doctor` shows the effective
values (`ssh -G`) and lists the options Fernwerk overrides.

### 6.3 Connections

- One ssh process per mount, no control socket (D12). Opened lazily on the
  first request; closed after 10 minutes without requests, which ends the
  authenticated connection. No reconnect on wake or in the background.
- While ssh is authenticating (spawn to SFTP VERSION), the menu shows
  "Connecting to <label>…" so a Touch ID prompt has visible context.
- Reconnect on demand with backoff 1 s, 2 s, 5 s, then the request fails
  with `serverUnreachable`.
- ssh stderr: the last 20 lines are kept (private in logs). Lines from the
  local ssh client (known patterns: `ssh:`, `Host key verification failed`,
  `Permission denied (`, `No … host key is known`, the remote host
  identification warning) are shown as the ssh message; anything else is
  labelled "remote output". Both pass the display policy (10.3).

## 7. SFTP (SFTPKit, run by fernwerk-sftp)

### 7.1 Protocol

SFTP version 3 (draft-ietf-secsh-filexfer-02): INIT, OPEN, CLOSE, READ,
WRITE, LSTAT, STAT, FSTAT, SETSTAT, FSETSTAT, OPENDIR, READDIR, REMOVE,
MKDIR, RMDIR, REALPATH, RENAME, READLINK; replies STATUS, HANDLE, DATA,
NAME, ATTRS. Extensions, used when advertised:

| Extension | Use | Without it |
|---|---|---|
| `posix-rename@openssh.com` | atomic replace | LSTAT target is a regular file, REMOVE, RENAME (documented gap) |
| `limits@openssh.com` | read/write length, open handles | 32 KiB, 16 handles |
| `fsync@openssh.com` | flush before rename | skip |
| `statvfs@openssh.com` | free space in status | omit |

Client: an actor with a request-ID table, one reader task, pipelined
requests, typed errors (`noSuchFile`, `permissionDenied`, `failure(message)`,
`connectionLost`, `protocolViolation`, `timeout`, `limitExceeded`).

### 7.2 Codec rules

Every length and count from the server is checked against the remaining
packet before use, with checked arithmetic; a violation is
`protocolViolation` and ends the session. Reply IDs must match an
outstanding request; types must match the request. Unknown packet types end
the session.

### 7.3 Limits and timeouts

| Item | Limit |
|---|---|
| Packet length | ≤ 256 KiB + 1 KiB header |
| `limits@openssh.com` read/write length | clamped to [4 KiB, 256 KiB] |
| Open handles | ≤ min(server limit, 16) |
| Requests in flight per mount | ≤ 64, of which ≤ 56 data requests |
| Entries per folder | ≤ 100 000 (more: folder fails visibly) |
| Name | ≤ 255 bytes UTF-8 |
| Path, symlink target | ≤ 4096 bytes |
| Extended attribute pairs in ATTRS | ≤ 64 |
| Timeout metadata request | 30 s |
| Timeout data request | 60 s |
| Timeout connect (spawn to VERSION, incl. Touch ID) | 120 s |
| Recursive delete | ≤ 10 000 entries |

A timeout ends the session (sftp-server is single-threaded; a hung request
blocks the rest) and the mount reconnects on the next request.

### 7.4 Scheduling

Metadata requests never wait behind data: they may use the 8 slots data may
not take, and they are sent first. Up to 4 transfers per mount run at once;
further transfers queue.

### 7.5 Download

1. LSTAT the path: must be a regular file (avoids opening a FIFO).
2. OPEN for reading; FSTAT the handle: regular file, size S, mtime M.
3. READ in chunks (pipelined) into the file descriptor; never more than S
   bytes; data beyond S or a short file is an error.
4. FSTAT again: S and M unchanged, else a retryable error; the partial file
   is discarded.
5. Progress at most 4 times per second; cancel closes the handle and
   discards the file.

### 7.6 Upload

1. If replacing: LSTAT the target; it must be a regular file, else fail.
   Remember its mode and uid.
2. Temporary name `.fernwerk-<32 hex from a CSPRNG>.part` in the target
   directory. OPEN with `WRITE|CREAT|EXCL` and permissions 0600. On "exists"
   retry with a new name, at most 3 times.
3. FSTAT the new handle to learn the user's uid on that server.
4. WRITE (pipelined), then `fsync@openssh.com` if available.
5. FSETSTAT the final permissions:
   - replacing a file owned by the same uid: its mode `& 0777` (never
     setuid, setgid or sticky);
   - replacing a file of another uid, or a new file: 0644.
6. CLOSE, then `posix-rename` onto the target (does not follow a symlink at
   the target). Without the extension: LSTAT target regular file, REMOVE,
   RENAME.
7. LSTAT the result and return it.

No in-place fallback: if the temporary file cannot be created the upload
fails with "directory not writable" (F4). On cancel or error the worker
removes the temporary file. fernwerkd keeps the names of its temporary
files per mount in `~/Library/Application Support/fernwerk/`; on reconnect
it removes leftovers that LSTAT shows as regular files owned by the user's
uid. Listings hide only those recorded names, nothing else (A5).

### 7.7 Remove, rename, mkdir

- REMOVE and RENAME act on the final path component without following it.
- Recursive delete walks on the client (9.7 decides whether it may run):
  READDIR, then for each entry by its LSTAT type: files and symlinks are
  REMOVEd as entries, real directories are recursed into, then RMDIR
  bottom-up. Never the mount root. Stops at 10 000 entries.
- RENAME without overwrite (OpenSSH fails if the target exists); with
  overwrite `posix-rename` after an LSTAT of the target.
- MKDIR with the server's default mode.

## 8. fernwerkd XPC services

### 8.1 Two services, per-role rights

| Mach service | Clients | Methods |
|---|---|---|
| `BZ2FAUGS9B.de.schreck-thomas.fernwerk.files` | extension only | `list`, `stat`, `download`, `upload`, `mkdir`, `rename`, `remove`, `cancel` |
| `BZ2FAUGS9B.de.schreck-thomas.fernwerk.control` | app, CLI | `ping`, `mounts`, `transfers`, `reload`, `refresh`, `doctor` |

Each listener sets one code signing requirement before `resume()`
(`setConnectionCodeSigningRequirement`, evaluated on the audit token):

```
anchor apple generic
and certificate 1[field.1.2.840.113635.100.6.2.6] exists
and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
and certificate leaf[subject.OU] = "BZ2FAUGS9B"
and identifier "<allowed identifier>"
```

`files` allows `de.schreck-thomas.fernwerk.provider`; `control` allows
`de.schreck-thomas.fernwerk` or `de.schreck-thomas.fernwerk.cli`. Clients set
the same requirement on their connection with the daemon's identifier
`de.schreck-thomas.fernwerk.daemon`. The Developer ID fields refuse Apple
Development builds (A2). There is no other requirement in any build.

### 8.2 API

All paths are mount-relative.

```
files:
  list(mount, path) -> [Entry]   // name, type(file|dir|symlink), size, mtime, mode, linkTarget?
  stat(mount, path) -> Entry
  download(mount, path, to: FileHandle, transferID) -> Entry
  upload(mount, from: FileHandle, toPath, replacing: Bool, transferID) -> Entry
  mkdir(mount, path) -> Entry
  rename(mount, from, to, overwrite: Bool) -> Entry
  remove(mount, path, baseVersion, recursive: Bool, knownChildren: [String: Version]?)
  cancel(transferID)
control:
  ping() -> version
  mounts() -> [MountStatus]      // name, label, effective user@host:port, state, lastError, pending, freeBytes?
  transfers() -> [Transfer]
  reload() -> ReloadResult
  refresh(mount?)
  doctor(mount?) -> [Check]
```

- Only plain value types cross the boundary; every `NSXPCInterface`
  argument with a collection gets an explicit class allowlist.
- Transfer IDs are scoped to the connection.
- Progress goes back through a callback interface exported by the client.

### 8.3 Policy enforced in the daemon

- Paths are **rejected, not normalized**, if they contain an empty, `.` or
  `..` component, NUL, a leading `/`, a component that fails the name policy
  (9.4), or exceed the limits of 7.3. The daemon joins valid paths with the
  mount root.
- `read_only` mounts refuse every mutating method.
- The mount root is never removed or renamed.
- Limits per connection: ≤ 256 pending requests; transfers as 7.4.
- Every mutating call is logged at info level (mount name public, path
  private, item count for deletes).

## 9. File Provider extension

`NSFileProviderReplicatedExtension`, one domain per mount, domain identifier
= mount name.

### 9.1 Item database

SQLite (system libsqlite3) per domain in the app group container, WAL mode,
**prepared statements with bound parameters only**.

```
items(id TEXT PRIMARY KEY,          -- UUID; rootContainer = path ""
      path TEXT UNIQUE NOT NULL,    -- mount-relative
      parent_id TEXT NOT NULL,
      type INTEGER, size INTEGER, mtime INTEGER, mode INTEGER, link_target TEXT,
      listed_at INTEGER)            -- folders: last successful listing, else NULL
changes(anchor INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT, kind INTEGER)   -- update|delete
```

Identity is path-based (SFTP v3 has no inode): local renames rewrite the
paths of the item and its descendants in one transaction; a server-side
rename appears as delete plus create.

### 9.2 Item mapping

- `itemVersion`: content `"<mtime>-<size>"`, metadata
  `"<mtime>-<size>-<mode>-<name>-<parent>"`.
- `contentType`: folder, symbolic link, or by extension, default `.data`.
- Capabilities: read, delete, rename, reparent; write for files;
  add-sub-items and content-enumerating for folders. Never trashing.
  `read_only`: read and enumerate only.
- `fileSystemFlags`: readable; writable for files when the mount is
  writable; **folders executable (traversal), files never executable**
  (F6, A6).
- Types other than file, directory, symlink are not enumerated.

### 9.3 Symlinks

Normalize the target lexically against the link's directory:

- stays inside the mount root: symlink item with a **relative**
  `symlinkTargetPath` (absolute targets inside the root rewritten);
- escapes the root, is empty, absolute outside the root, or longer than
  4096 bytes: **not enumerated**, logged once per folder (D11).

Symlink items are never containers; Fernwerk never lists through them.
Delete and rename act on the link. Creating symlinks or aliases locally is
excluded from sync.

### 9.4 Names

Not enumerated (logged once per folder, counted in status):

- empty, `.`, `..`, containing `/` or NUL, invalid UTF-8, longer than 255
  bytes;
- containing C0 or C1 control characters or DEL;
- containing bidi controls (U+061C, U+200E, U+200F, U+202A–U+202E,
  U+2066–U+2069) or zero-width characters (U+200B–U+200D, U+2060, U+FEFF);
- package directories (`.app`, `.bundle`, `.pkg`, `.mpkg`, `.prefPane`,
  `.kext`, `.plugin`, `.osax`, `.workflow`, `.saver`, `.scptd`,
  case-insensitive) (D13, D30);
- Fernwerk's own recorded temporary files (7.6).

Names that collide case-insensitively or after Unicode normalization:
**none of them is shown**, the folder shows a warning in status (independent
review M4; stricter than A8, because any choice lets a co-user decide which
file the user edits). The same policy applies to names created locally.

### 9.5 Quarantine

Every file item carries `com.apple.quarantine` (agent "Fernwerk", current
time) in `extendedAttributes`; `fetchContents` also sets it on the
downloaded file before returning it. **Acceptance criterion of M3 (V1)**: a
materialized file has the attribute, and opening a `.command` file from the
mount shows the Gatekeeper dialog. If macOS strips the attribute, stop and
ask the owner.

**Outcome (D19):** macOS 27.2 strips the attribute in both ways; the owner
accepted this. Files carry no quarantine; the remaining protection is no
local exec bit, hidden packages and the name and symlink policies.

### 9.6 Enumeration and refresh

- `enumerateItems` for a folder: list through the daemon, upsert, set
  `listed_at`, return items; page above 2 000 entries.
- Working set: `enumerateItems` empty; `enumerateChanges(from:)` replays
  `changes` after the anchor; `currentSyncAnchor` is the highest anchor;
  anchors older than the log return `.syncAnchorExpired`. Folder
  enumerators answer from the same log filtered by parent. Keep the last
  50 000 rows.
- Refresh on open, no timers: when the system creates or queries a folder
  enumerator, re-list that folder in the background, at most once per 5 s
  per folder; diff, write `changes`, signal the working set and the folder.
  If M3 shows the system does not query on re-entry (V6), use
  `item(for:)` on folders and `materializedItemsDidChange`, same throttle.
- Manual refresh (`fernwerk refresh`, menu): re-list every folder with
  `listed_at`, breadth-first, concurrency 4, then signal; the request
  reaches the extension through `signalEnumerator(for: .workingSet)` and a
  generation counter in the app group UserDefaults.

### 9.7 Content and mutations

- `fetchContents`: file in `temporaryDirectoryURL()`, write handle to
  `download`, Progress wired (cancel → `cancel`), quarantine (9.5).
- `createItem`: folder → mkdir; file → upload (nil URL = empty file);
  symlink or alias → excluded. Existing remote name without
  `.mayAlreadyExist` → `.filenameCollision`.
- `modifyItem`: rename/reparent → rename and DB rewrite; contents → upload
  with `replacing: true`; `baseVersion` ignored for writes (last writer
  wins). Metadata Fernwerk does not store (tags, Finder info, dates, xattrs)
  is acknowledged and dropped.
- `deleteItem` (A4, independent review M1):
  - the daemon LSTATs the item and compares type, size and mtime with
    `baseVersion`; on mismatch it refuses (`.deletionRejected`, V4) and the
    extension re-lists the parent;
  - recursive: the extension sends the versions of all known descendants;
    the daemon walks (7.7) and refuses before deleting anything if any
    remote entry is unknown or changed;
  - "not found" counts as success; rows of the item and descendants are
    removed.
- Every completion handler is called exactly once, also on cancellation.

### 9.8 Partial reads (M6)

`NSFileProviderPartialContentFetching`: ranges mapped to READ calls on an
FSTAT-checked handle, aligned as the API requires.

### 9.9 Error mapping

| Source | File Provider error |
|---|---|
| noSuchFile | `.noSuchItem` |
| permissionDenied | `NSFileWriteNoPermissionError` / `NSFileReadNoPermissionError` |
| daemon unreachable, ssh exit, worker exit, timeout | `.serverUnreachable` |
| auth failed, host key unknown or changed | `.notAuthenticated`, ssh line in status |
| disk full, quota | `.insufficientQuota` |
| name exists | `.filenameCollision` |
| version mismatch or unknown children on delete | `.deletionRejected` (V4) |

Fernwerk never offers to accept or replace a host key; the user fixes that
in the terminal.

## 10. CLI and menu bar

### 10.1 fernwerk

`Fernwerk.app/Contents/MacOS/fernwerk`; `make cli` or `fernwerk
install-cli` links it into `~/.local/bin`.

```
fernwerk status [--json]   mounts, effective user@host:port, state, pending, last error, transfers
fernwerk reload            re-read config, activate pending mounts (D14)
fernwerk refresh [mount]
fernwerk doctor [mount]    config; daemon reachable; extension enabled (domain userEnabled);
                           agent socket and keys in the daemon's environment; ssh -G effective
                           values and overridden options; alias check; SFTP session: INIT,
                           REALPATH, LSTAT and OPENDIR of the root. No remote commands.
fernwerk open [mount]
fernwerk log [-f]
fernwerk version
```

Exit codes: 0 ok, 1 runtime error, 2 usage error, 3 daemon unreachable.
Errors as `fernwerk: <message>` on stderr (conventions).

### 10.2 Menu bar app

SwiftUI `MenuBarExtra`, menu style. Per mount: state dot, label, last
error, pending reload, "Open in Finder", "Refresh". Global: transfers with
progress, "Connecting to …" while authenticating, "Reload config", "Open
config folder", "Run doctor" (Terminal with the mount name as a separate,
quoted argument), "Start at login", "Quit".

First launch (LaunchServices start, D4): register the agent and the login
item, create an example config if none exists, check the extension's
`userEnabled` and point to System Settings → General → Login Items &
Extensions → File Providers.

### 10.3 Display policy

Every server- or co-user-controlled string (file names, SFTP status
messages, ssh stderr, labels) passes one function in FernwerkCore before it
reaches the CLI, the menu or a notification: control, bidi and zero-width
characters escaped, length capped at 300 characters. CLI output never
contains raw escape sequences from outside.

## 11. Security requirements (checklist)

- [ ] No SFTP parsing outside `fernwerk-sftp`; worker sandboxed before the
      first read; probe tests pass.
- [ ] fernwerkd re-validates all worker replies.
- [ ] ssh argv exactly as 6.1, alias after `--`, never a shell.
- [ ] Two XPC services with the requirements of 8.1; no other requirement.
- [ ] Policy of 8.3 in the daemon.
- [ ] Upload, remove and rename exactly as 7.6 and 7.7; no in-place write.
- [ ] Symlinks, names, packages as 9.3 and 9.4; quarantine as 9.5; no
      executable bit on files.
- [ ] Limits and timeouts of 7.3 with tests.
- [ ] SQL only with bound parameters.
- [ ] Display policy of 10.3 for every external string.
- [ ] Logs: paths, names, host aliases, ssh output private; mount names
      public.
- [ ] Hardened runtime, library validation, no `get-task-allow`, no
      ad-hoc builds.
- [ ] No secrets stored, logged or sent over XPC.
- [ ] SECURITY.md with sections 3.1 to 3.3.

## 12. Testing

- **Unit** (SFTPKit, FernwerkCore): codec round trips; malformed and hostile
  packets (wrong lengths, counts, IDs, types, oversize); limits; config
  (rejections, unknown keys, alias rules); path rejection; name policy;
  symlink normalization; display policy; ssh argv; item DB diffing and
  anchors.
- **Fuzz** like the siblings (`FuzzTests`, short in CI, long nightly, ASan
  job) for the codec, the worker control channel and the policies.
- **Worker sandbox probes:** file read in `~` and `/`, network connect,
  mach-lookup, process spawn, `proc_pidinfo` of another process — all
  denied.
- **Local integration** (no network, `/usr/libexec/sftp-server` as child
  process; CI): large folders; 1 GiB sparse file pipelined with checksum;
  cancel; atomic replace; temporary file mode 0600 while uploading;
  pre-planted symlink at the temporary name refused; replacing a symlink
  target refused; setuid bit never copied; recursive delete with a symlink
  inside removes the link and leaves its target; unknown child refuses the
  delete; posix-rename fallback; timeouts with a stalled server; limits.
- **XPC** (local, needs the Developer ID): a binary signed with another
  identifier is refused by both services; the extension's identifier cannot
  use `control` and the CLI cannot use `files`.
- **Test host** (only with `FERNWERK_TEST_HOST` and `FERNWERK_TEST_PATH`;
  only inside `<path>/fernwerk-test-<uuid>/`, only that directory deleted;
  D10): real ssh, unknown host key fails cleanly (regression of S3), kill
  ssh and kill worker recover, 5 GiB upload and download with checksum.
- **End-to-end checklist** (`docs/testing.md`, `fileproviderctl` where
  possible): browse, open, copy in and out, rename, move, delete, refresh on
  reopen, network loss during transfer, sleep/wake, config reload, pending
  reload of a new host, quarantine and Gatekeeper dialog, escaping symlink
  hidden, package directory hidden.

Never run tests against any host or path other than the test host and path.

## 13. Build and release

- SwiftPM and Makefile as the siblings (D1). **Every build of the bundle is
  signed with the Developer ID** (`SIGN_ID` required by `make app`): File
  Provider and the app group need the Team ID, and without ad-hoc builds no
  weaker code signing requirement exists anywhere. CI on pull requests
  builds and tests the libraries and executables without signing.
- Release: hardened runtime, notarytool, staple, DMG and ZIP,
  `SHA256SUMS`, SPDX SBOM, build provenance and SBOM attestations, version
  from the tag (conventions).
- CI hardening (A3, independent review H6):
  - pull request workflows use `pull_request` (never
    `pull_request_target`), `permissions: contents: read`, no secrets;
  - the release job runs only on `v*` tags, in a GitHub environment
    `release` with required approval by the owner and tag protection;
  - signing certificate in an ephemeral keychain, deleted at the end;
    notary API key with the Developer role;
  - all actions pinned by commit SHA; Dependabot weekly.
- README: what it is, requirements, install, config example, SSH
  prerequisites (key in the agent, host in `known_hosts` via one terminal
  login), pinned ssh options, troubleshooting with `fernwerk doctor`,
  limitations (sections 2, 3.3, 9.3, 9.4), local copies and FileVault,
  uninstall.

## 14. Milestones

At least one commit per milestone; each ends with its acceptance check.

| # | Scope | Acceptance |
|---|---|---|
| M0 | Conventions, spikes S1–S3, security reviews | Done (D1–D15) |
| M1 | SFTPKit (codec, client, scheduler, download/upload/delete algorithms) and FernwerkCore policies (names, paths, symlinks, display, config, ssh argv) | Unit, fuzz and local integration tests green, including the 1 GiB transfer and every security case of 12 that needs no daemon |
| M2 | fernwerk-sftp worker, fernwerkd (config, D14, policy, two XPC services), CLI status/reload/doctor | doctor passes against the test host; killing ssh and killing the worker both recover on the next call; sandbox probes pass; XPC identity tests pass; fd passing decided (V3) |
| M3 | Extension read-only: domains, item DB, enumeration, fetchContents, refresh on open and manual | Mount in Finder; 5 GiB copy out with progress and cancel; a file created on the server appears within 5 s after re-entering its folder, no timer; quarantine and Gatekeeper dialog (V1); escaping symlink and package directory not shown |
| M4 | Write path: create, modify, rename, move, delete | 5 GiB copy in with matching checksum; replacing keeps the mode (same owner); temporary file 0600 during upload; interrupted upload leaves no partial target; delete with an unknown child is refused |
| M5 | Menu bar app, login item, first run, CLI complete | Fresh user account: install, write config, `fernwerk reload`, mount works after logout/login without opening the app (V7) |
| M6 | Partial content fetching, performance | Quick Look on the tail of a 2 GiB log does not download the whole file; throughput within 20 % of the `sftp` CLI on the same link |
| M7 | Release pipeline, README, SECURITY.md | Tagged build in the protected environment produces a notarized DMG that passes `spctl --assess` on a clean Mac |

## 15. Verifications with decision rules

| # | What | When | Rule if it fails |
|---|---|---|---|
| V1 | Quarantine survives on materialized files; Gatekeeper dialog | M3 | Stop, ask the owner |
| V2 | `symlinkTargetPath` becomes a local symlink | M3 | Keep 9.3 regardless; record |
| V3 | `SCM_RIGHTS` into the sandboxed worker works | M2 | fernwerkd relays data with offset and size checks |
| V4 | `.deletionRejected` exists and makes the system re-sync | M4 | Nearest existing error that re-syncs; record |
| V5 | `sandbox_init` profile on macOS 27 | M2 | Stop, ask the owner (no unsandboxed fallback) |
| V6 | System queries folder enumerators on re-entry | M3 | Triggers of 9.6 |
| V7 | Fresh account works without opening the app | M5 | First-run must open the app once; document |
| V8 | `macos-27` runner exists | M1 | `macos-26`, macOS-27-only tests skipped (D7) |

## 16. Working rules for the implementing agent

- Milestone by milestone; report and stop after each.
- Where this plan has no rule, record the finding in `docs/decisions.md`,
  pick the option with less privilege, and flag it.
- No dependencies beyond swift-argument-parser.
- Do not change files under `~/.ssh` or `~/.config` other than creating an
  example Fernwerk config when none exists.
- Do not connect to any host other than the test host.
