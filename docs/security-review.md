# Security review of the implementation plan

Review of the plan (sections 3 to 11) before M1, 2026-12-16. Each finding
names the plan section it changes, the attack, and the proposed change.
Findings marked **owner** need a decision; the others are proposed as
corrections of the plan.

## Assets and attackers

Assets, most valuable first:

1. **The user's SSH access to every host** in `~/.ssh/config` through the
   ssh-agent (work, home, possibly root). Fernwerk must never become a
   way to reach hosts other than the mount's own.
2. Integrity of the local Mac: files outside the File Provider domains,
   code execution.
3. Integrity and confidentiality of remote files on the mounted servers,
   including the user's files outside the mount root (e.g.
   `~/.ssh/authorized_keys` on the server).
4. Availability (Finder must not hang).

Attackers. The plan lists the first three; 4 to 6 are missing:

1. A malicious or compromised server (sends arbitrary SFTP replies).
2. A local process that tries to use fernwerkd's Mach service.
3. A compromised File Provider extension.
4. **Other users on a shared server** with write access to the mounted
   directory (a university file server is such a server). They cannot send
   protocol replies but can plant symlinks and swap files between two
   Fernwerk operations.
5. **Malicious file contents and names** delivered to the Mac and opened by
   the user (executables without Gatekeeper check, spoofed names).
6. A network attacker (handled by OpenSSH host keys, provided Fernwerk
   cannot weaken the host key policy, see F2).

Out of scope, as for any user-level tool: malware already running
unsandboxed as the same user (it can use the ssh-agent directly), root, a
compromised OpenSSH.

## F1 (owner): A malicious server must not reach the ssh-agent

**Plan 3, 6.** fernwerkd is unsandboxed, holds the ssh-agent socket in its
environment and parses every byte the server sends. One memory-safety bug
in the SFTP decoder (Swift reduces but does not exclude this: unsafe
buffers, C interop, the runtime) lets a malicious server run code as the
user, outside any sandbox. From there it uses the agent to log in to every
other host: lateral movement from one weak server to all of them.

**Change:** privilege separation as in hexwerk's sandboxed parser (#102).

- fernwerkd (unsandboxed) only reads the config, spawns `/usr/bin/ssh`,
  validates and confines paths, and enforces policy (read-only, mount root).
  It never parses SFTP.
- A sandboxed XPC service `FernwerkSFTP` (no network, no file access, no
  app group) speaks SFTP. fernwerkd passes it the ssh child's stdin/stdout
  file descriptors and, per transfer, the extension's file handle. One
  service instance per mount, so one malicious server cannot touch another
  mount's session.
- A compromised worker can still do anything over its own SFTP channel to
  its own server (it holds the pipe), but nothing on the Mac and nothing on
  other hosts.

Cost: one more target and process, fd passing over XPC, and the worker's
replies are a new trust boundary that fernwerkd validates again (names,
sizes, counts). Effort estimate: about one extra day in M1/M2.

## F2: Fernwerk must pin the security-relevant ssh options

**Plan 6.1.** ssh takes the first value it sees, so Fernwerk's `-o` options
override `~/.ssh/config` (D6). The plan uses this only for multiplexing.
It should also make sure a long-lived Fernwerk connection never carries
more than SFTP, whatever the user's config says for that host:

```
-o StrictHostKeyChecking=yes     # no TOFU, no "no": unknown/changed keys fail
-o ForwardAgent=no               # a server root could otherwise use the agent
                                 # for the whole ControlPersist lifetime
-o ClearAllForwardings=yes -o ForwardX11=no
-o PermitLocalCommand=no
-o UpdateHostKeys=no             # known_hosts changes only by the user
```

`StrictHostKeyChecking=yes` matches the plan's rule that host keys are
accepted only in the terminal. Because the ControlPath is Fernwerk's own,
the master connection is never shared with interactive sessions that may
forward the agent.

**Also:** drop the `ssh_path` config key. It turns the config file into a
way to run any program from the daemon, for no requirement. Always
`/usr/bin/ssh` (SIP-protected). `ssh_auth_sock` stays (needed for
IdentityAgent-less setups), validated as an absolute path to a socket owned
by the user.

**Alias:** instead of "no leading `-`, no whitespace", an allowlist
`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$` (no `@`, `:`, `%`, `/`), still after
`--`.

## F3 (owner): Server symlinks must not become local symlinks that escape

**Plan 8.2.** A symlink item is materialized by File Provider as a real
symlink in the domain folder. The plan passes READLINK's target verbatim.
A malicious server (or co-user, attacker 4) creates `notes.txt ->
/Users/alice/.zshrc` or `-> ../../../../.ssh/config`. Fernwerk never follows
it, but Finder, editors and `cp` do: the user opens "notes.txt", edits and
saves, and overwrites a local file outside the domain.

**Change:** normalize each target lexically against the link's directory.

- Stays inside the mount root: present as a symlink with a **relative**
  target (absolute targets inside the root are rewritten to relative).
- Escapes the mount root, or cannot be normalized: **owner decision**:
  (a) not enumerated, logged once per folder (simplest, my proposal), or
  (b) shown as an empty read-only file without content.

## F4: Server-side symlink and swap races (attacker 4)

**Plan 6.4, 8.6.** SFTP has no `openat`/`O_NOFOLLOW`; OPEN, OPENDIR, SETSTAT
and intermediate path components follow symlinks on the server. A co-user
with write access to the mount can redirect Fernwerk's writes as the user's
own account to files outside the mount, e.g. the user's
`~/.ssh/authorized_keys` on that server.

Changes:

- Temporary upload file: OPEN with `CREAT|EXCL` (`SSH_FXF_EXCL`), name from
  a CSPRNG. A planted symlink at that name makes the open fail instead of
  being followed. Retry with a new name, at most 3 times.
- Final step `posix-rename`: replaces the directory entry and does not
  follow a symlink at the destination. Safe.
- **Remove the in-place `TRUNC` fallback.** It follows a symlink planted at
  the target name. If the temporary file cannot be created, the upload
  fails with a clear error ("directory not writable"). This is the one
  plan behaviour I cannot make safe.
- Replacing a file: `LSTAT` the target first; refuse if it is not a regular
  file (no copying of permission bits from a symlink's target).
- Recursive delete is done by the client, never by following: `LSTAT`
  each entry, `REMOVE` symlinks and files as entries, recurse only into
  real directories, never delete the mount root. A residual race (a
  directory swapped for a symlink between LSTAT and OPENDIR) remains;
  it is documented in SECURITY.md as a limitation of SFTP v3.
- `REMOVE target then RENAME` fallback (no posix-rename): only after
  `LSTAT` shows a regular file; the gap between both steps is documented.

## F5: XPC service: tighter peer checks, policy in the daemon

**Plan 7, 8.2.**

- **Pin exact identifiers, not only the Team ID.** "Same Team ID" also
  admits lesewerk and hexwerk, and hexwerk parses hostile files and runs
  scripts. Requirement for clients:
  `anchor apple generic and certificate leaf[subject.OU] = "BZ2FAUGS9B"
  and (identifier "de.schreck-thomas.fernwerk.provider" or identifier
  "de.schreck-thomas.fernwerk" or identifier "de.schreck-thomas.fernwerk.cli")`.
  Clients check the daemon against its identifier the same way.
  `setCodeSigningRequirement` checks the audit token, not the PID.
- **No bypass for ad-hoc builds in release code.** Local unsigned builds
  use a compile-time flag that a release build cannot have; `make dist`
  fails if it is set.
- **Per-client rights.** The CLI and the menu bar app get status, reload,
  refresh, doctor; only the extension gets list/stat/download/upload/
  mkdir/rename/remove. A compromised menu bar app cannot delete files.
- **`read_only` is enforced in fernwerkd**, not only by the extension's
  capabilities, so a compromised extension cannot write to a read-only
  mount.
- Transfer IDs are scoped to the connection: `cancel` cannot reach another
  client's transfer.
- `NSXPCInterface` with explicit class allowlists for every collection
  argument; only plain value types cross the boundary.
- Limits per connection: path length 4096 bytes, name 255 bytes, at most
  N concurrent transfers, request rate cap.

## F6: Content and names from the server

**Plan 8.2, 8.6, 9.**

- **Quarantine downloaded files** (`com.apple.quarantine` with Fernwerk as
  agent) so Gatekeeper checks executables and apps from a server before they
  run. Verify in M3 whether File Provider sets it; if not, Fernwerk sets it
  on the fetched file before handing it over.
- **Names:** besides `/`, NUL, `.`, `..`: skip names with C0/C1 control
  characters, Unicode bidi overrides and isolates (U+202A–U+202E,
  U+2066–U+2069: `invoice‮fdp.app` displays as `invoiceppa.pdf`), and
  names longer than 255 bytes. Logged, documented.
- **Server strings are sanitized before display**: SFTP status messages
  and ssh stderr go to the menu, `fernwerk status` and doctor. Escape
  control characters and cap length, so a server cannot inject terminal
  escape sequences into the user's terminal (hexwerk has the same rule,
  TerminalTextTests).
- No `executable` flag from remote mode bits on fetched content (display
  only, as the plan says; stated explicitly because the item's
  `fileSystemFlags` would otherwise set it locally).

## F7: Resource limits and timeouts (availability)

**Plan 6.2, 8.3.** The plan caps packet and listing sizes without numbers.
Proposed: packet ≤ 256 KiB plus the `limits@openssh.com` values when lower;
READDIR entries per folder ≤ 100 000 (then the folder errors visibly);
attribute extension count ≤ 64 and their total size bounded; every request
has a timeout (metadata 30 s, data chunk 60 s) so a server that stops
answering cannot hang Finder; a download never writes more bytes than the
size LSTAT reported.

## F8: Smaller items

- **SQL:** every statement with bound parameters, never string building.
  Names from the server are attacker-controlled.
- **Config:** size limit (64 KiB), unknown keys are an error (typos must
  not silently disable `read_only`).
- **ControlPath directory:** created 0700, then verified with `lstat`
  (owner is the user, not a symlink, mode 0700) before use.
- **Logs:** remote paths and names private, as planned; ssh stderr lines
  also private (they contain host names and user names).
- **Deletion = data loss:** with no trash, any bug that makes File Provider
  report deletions removes server files permanently. Not a security fix,
  but the deletion path gets the strictest tests (root never deleted,
  domain removal never propagates deletes, `.mayAlreadyExist` re-imports
  never delete).
- **Release:** keep the siblings' supply-chain measures (pinned actions,
  provenance and SBOM attestations, notarization). Only dependency is
  swift-argument-parser.

## Not changed

Checked and kept as planned: no secrets stored; host keys only through
OpenSSH; extension without network; Mach service name under the app group
(other sandboxed apps cannot look it up); hardened runtime without
exceptions; `--` before the alias; argument array, no shell; mount-relative
paths confined lexically in the daemon (the server-side part is F4).

## Additions from the independent review

An independent reviewer read only the original plan
(`docs/security-review-independent.md`, same day). It confirmed F1-level
(the parser in the unsandboxed daemon). Its C1, H1, H2, H3, H5, M3, L1 to L5
and L8 match F2 to F8. It found these additional points:

- **A1 (its H4, owner):** the ControlMaster socket with `ControlPersist`
  lets any process of the user open new sessions to that host without
  another Touch ID confirmation, and it outlives fernwerkd. With Secure
  Enclave keys this lowers the bar Touch ID sets. Proposed: no
  ControlMaster; one ssh process per mount, and the SFTP service schedules
  metadata requests ahead of bulk data on that one channel (data requests
  in flight are capped so a listing waits for at most one window).
- **A2 (its H3):** the requirement must also demand the Developer ID
  certificate (`certificate leaf[field.1.2.840.113635.100.6.1.13]`), so
  Apple Development builds of the same team (debuggable, `get-task-allow`)
  are refused.
- **A3 (its H6):** the Developer ID certificate signs all three apps.
  Secrets only in the tag-triggered release job behind a protected GitHub
  environment with required approval; no secrets in any workflow that runs
  on pull requests; actions pinned by SHA (already convention).
- **A4 (its M1):** delete compares before it removes. A recursive delete
  lists the folder on the server first and fails with
  `NSFileProviderError(.directoryNotEmpty)`-style refusal if it contains
  children the item database does not know (content the user never saw).
  A non-recursive delete checks the item's version against the server.
- **A5 (its M2):** temporary upload files are created with mode 0600; the
  copied permission bits never include setuid, setgid or world-writable;
  only temporary files owned by the user's own uid are hidden from
  listings (others cannot hide files by naming them like Fernwerk's).
- **A6 (its C1):** quarantine becomes an M3 **acceptance criterion**:
  a materialized file carries `com.apple.quarantine`, and opening a
  `.command` file or an `.app` from the mount shows the Gatekeeper dialog.
  If macOS strips the attribute, stop and decide again. No local
  executable bit, as in F6.
- **A7 (its C1, owner):** directories with package extensions (`.app`,
  `.bundle`, `.pkg`, `.mpkg`, `.prefPane`, `.kext`, `.plugin`, `.osax`)
  are not enumerated.
- **A8 (its M4):** of names that collide case-insensitively or after
  Unicode normalization, the one with the bytewise smallest name is shown,
  not the first the server sends; a warning lists the others.
- **A9 (its M5, owner):** a config change that adds a mount or changes a
  mount's host is not activated by the file watcher; it waits for
  `fernwerk reload` or a confirmation in the menu. Other changes apply
  automatically as planned.
- **A10 (its L2):** doctor runs `ssh -G <alias>` and warns when no `Host`
  block matched (a typo would otherwise fall through to DNS).
- **A11 (its L6):** downloads verify with `FSTAT` on the open handle
  (regular file, size, mtime) instead of a second path-based `LSTAT`.
- **A12 (its L7):** README documents that remote files are cached locally
  (FileVault recommended, Time Machine includes them unless excluded, how
  removing a mount deletes the cache).
- Plan text: "symlinks are never traversed" is wrong over SFTP v3; the
  server follows intermediate symlinks. SECURITY.md states the property
  as it is (F4).
