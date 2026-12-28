# Decisions

Findings of Phase 0 (2026-12-16, macOS 27.2.1, Swift 6.4.2 from the Command
Line Tools) and the decisions taken from them. Spike sources:
`spikes/s1s2/` (throwaway, one Makefile, plain `swiftc`).

## D1: No Xcode project; SwiftPM and a Makefile

The siblings build without Xcode (see `docs/conventions.md`), and Xcode is not
installed on the build Mac. Fernwerk does the same: `Package.swift` for the
libraries and executables, `make app` assembles `Fernwerk.app` with the
extension in `Contents/PlugIns/FernwerkProvider.appex`.

Verified in the spike: an app extension builds with
`swiftc -application-extension … -Xlinker -e -Xlinker _NSExtensionMain`, its
`Info.plist` carries `CFBundlePackageType XPC!` and the `NSExtension`
dictionary, and it is accepted by pluginkit and fileproviderd when signed with
the Developer ID. No provisioning profile is needed for the app group
`BZ2FAUGS9B.de.schreck-thomas.fernwerk`. The plan's XcodeGen fallback is not
used.

## D2: Configuration is JSON

The siblings' convention is JSON (`~/.config/hexwerk/settings.json`), so the
plan's TOML shape becomes `$XDG_CONFIG_HOME/fernwerk/settings.json` or
`~/.config/fernwerk/settings.json`, decoded with Foundation's `JSONDecoder`
(no dependency). Unlike hexwerk, errors are reported (plan section 5).
JSON has no comments: the example config contains one mount and no optional
keys; the README documents them.

```json
{
  "mounts": [
    { "name": "data", "host": "myserver", "path": "/srv/data" }
  ]
}
```

## D3: Spike S1 passed (extension → LaunchAgent over XPC)

The agent is registered with `SMAppService.agent(plistName:)`; its plist in
`Contents/Library/LaunchAgents` uses `BundleProgram` and declares the Mach
service `BZ2FAUGS9B.de.schreck-thomas.fernwerk.spike.xpc`. The sandboxed
extension (entitlements: app sandbox and the app group only, no network)
connected with `NSXPCConnection(machServiceName:)` during root enumeration
and got the reply; launchd started the agent on demand (`ppid=1`). The
`NSFileProviderServiceSource` fallback is not needed.

## D4: Spike S2 passed (fernwerkd may manage domains)

The agent executable (inside the app bundle, own signing identifier, same
team) called `NSFileProviderManager.add`, `remove`,
`getDomainsWithCompletionHandler` and `signalEnumerator(for:)` successfully.
fernwerkd therefore owns the domains; the menu bar app is a thin client. No
single-process collapse.

Conditions found on the way, each with a consequence:

- fileproviderd attributes a caller to the app of its **responsible
  process**. The app executable started from a terminal is attributed to the
  terminal and gets `NSFileProviderError -2001` ("can't find the provider for
  the calling bundle"). Started through LaunchServices (`open`) it works.
  → The `fernwerk` CLI never calls `NSFileProviderManager`; everything goes
  through fernwerkd (as planned).
- Before the app had been launched through LaunchServices once, the agent got
  the same `-2001`; afterwards it worked. → The first-run flow (M5) launches
  the app; M5's acceptance test checks a fresh account.
- A new provider is **user-disabled** until the user turns it on in System
  Settings → General → Login Items & Extensions → File Providers. Until then
  the domain folder exists but every access fails with `EDEADLK` ("Resource
  deadlock avoided") and fileproviderd logs `-2011 domainDisabled`.
  → First run and `fernwerk doctor` check the domain's `userEnabled` and say
  where to switch it on.

## D5: Spike S3 passed (ssh from the LaunchAgent)

Against a test host (OpenSSH, reached by IP from
`~/.ssh/config`), from the agent:

- `SSH_AUTH_SOCK` under launchd is the system agent socket
  (`/var/run/com.apple.launchd.*/Listeners`), not the shell's. The key is
  there because `~/.ssh/config` has `UseKeychain yes` and `AddKeysToAgent
  yes`. INIT/VERSION completed in 0.5 s, protocol version 3.
- Second session through the ControlMaster socket in
  `~/Library/Caches/<dir>/cm/%C`: 0.1 s. The socket path is 77 bytes for
  this user; ssh adds a 17-byte temporary suffix while creating it, so the
  limit (104) leaves about 10 bytes for longer home paths. Keep the
  directory name short (`~/Library/Caches/fernwerk/cm`).
- Unknown host key (`UserKnownHostsFile=/dev/null`,
  `StrictHostKeyChecking=yes`): exit 255 after 0.2 s, no prompt, stderr
  "No ED25519 host key is known for … Host key verification failed."
  This line is what status, menu and doctor show.
- Server extensions: `posix-rename@openssh.com`, `statvfs@openssh.com`,
  `fstatvfs@openssh.com`, `hardlink@openssh.com`, `fsync@openssh.com`,
  `lsetstat@openssh.com`, `limits@openssh.com`, `expand-path@openssh.com`,
  `copy-data`, `home-directory`, `users-groups-by-id@openssh.com`.

**Not verified:** a Secure Enclave key with a Touch ID prompt. The owner's
agent holds one Ed25519 key from the keychain, no Secure Enclave key. The
`ssh_auth_sock` override and its doctor check stay in the plan; IdentityAgent
is the documented fix.

## D6: Fernwerk's `-o` options win over `~/.ssh/config`

The plan says user options win where they conflict, except BatchMode. ssh
takes the first value it sees and the command line comes first, so the
options Fernwerk passes (`BatchMode`, `ControlMaster`, `ControlPath`,
`ControlPersist`, `ServerAliveInterval`, `ServerAliveCountMax`) always win;
everything else (user, port, key, ProxyJump, host key policy) comes from
`~/.ssh/config`. This is wanted here: the owner's `ControlPath
/tmp/ssh-cm-%i/%C` relies on a directory that `.zshrc` creates, which does
not exist for a process started by launchd.

## D7: Deployment target macOS 27

The siblings use `.macOS("26.0")`; the plan says current release only, so
`.macOS("27.0")` and `LSMinimumSystemVersion 27.0`. GitHub's `macos-27`
runner availability is checked at M1 (CI); fallback is `macos-26` with tests
that need macOS 27 skipped.

## D8: German translation as in the siblings

Owner decision (2026-12-16). Menu bar app, CLI messages and user-facing
errors get a German translation, built like hexwerk's `L10n` (issue #40
there): English source literals in `L("…")`, German tables compiled into
FernwerkCore (no String Catalogs, which need Xcode), language from
`FERNWERK_LANG`, then `LC_ALL`/`LC_MESSAGES`/`LANG`, then the macOS language
list. `LocalizationTests` fails on missing or unused translations and on
mismatched format specifiers. Logs, code, comments, docs and the man page
stay English; CLI help texts stay ASCII in English for generate-manual.
Domain display names come from the config (`label`), so they are not
translated.

## D9: Direct commits on `main` until version 0.1

Owner decision (2026-12-16). Until v0.1 Fernwerk is developed locally with
commits straight on `main`, at least one per milestone; no GitHub repository,
issues or pull requests yet. From v0.1 on, the siblings' GOVERNANCE process
applies (issue first, one pull request per issue, squash merge by the
maintainer, required CI checks).

## D10: Tests against the test host are app tests

Owner decision (2026-12-16). The integration tests connect to
`FERNWERK_TEST_HOST` (a lab server) and work in
`FERNWERK_TEST_PATH` (a test folder) as an ordinary SFTP client.
They are not server administration: no journal lines, no host notes. The
limits of plan section 11 stay: only the test host, only inside
`<path>/fernwerk-test-<uuid>/`, and only that directory is deleted.

## D11: Security review accepted

Owner decision (2026-12-16). All findings F1 to F8 of
`docs/security-review.md` are accepted and change the plan:

- F1: SFTP is spoken by a sandboxed XPC service `FernwerkSFTP`, one
  instance per mount; fernwerkd only spawns ssh, passes the pipe file
  descriptors and enforces policy. SFTPKit stays a pure library; the
  service is a new target.
- F2: pinned ssh options, no `ssh_path` key, alias allowlist.
- F3: symlinks whose target escapes the mount root are not enumerated
  (option a), logged once per folder; others get a relative target.
- F4: `CREAT|EXCL` temporary files, no in-place `TRUNC` fallback, LSTAT
  checks, client-side recursive delete that never follows symlinks.
- F5 to F8: as written there.

An independent review of the original plan follows; its results are
recorded here when they arrive.

## D12: No ControlMaster; one ssh process per mount

Owner decision (2026-12-16), security review A1. Fernwerk passes
`-o ControlMaster=no -o ControlPath=none`: no control socket exists that
other processes of the user could use without a new Touch ID
confirmation. Each mount has one ssh process, owned by fernwerkd and used by
that mount's FernwerkSFTP service. Metadata requests go ahead of bulk data:
data requests in flight are capped per transfer so a listing waits for at
most one window. This replaces plan 6.3 (control session plus two transfer
sessions) and the ControlPath parts of 6.1; the throughput target of M6
still applies (the `sftp` CLI also uses one channel).

## D13: Package directories are not shown

Owner decision (2026-12-16), security review A7. Directories whose name
ends in `.app`, `.bundle`, `.pkg`, `.mpkg`, `.prefPane`, `.kext`, `.plugin`
or `.osax` (case-insensitive) are not enumerated, logged once per folder,
listed in the README's limitations. Independent of the quarantine check of
M3 (A6), which still applies to all files.

## D14: New hosts need an explicit reload

Owner decision (2026-12-16), security review A9. The file watcher applies
config changes automatically, except a new mount or a changed `host` of an
existing mount: those wait for `fernwerk reload` or "Reload config" in the
menu, and status shows "pending: reload to activate". Removing a mount still
applies automatically (it only reduces access).

## D15: All other review findings are accepted

Owner decision (2026-12-16): A2 to A6, A8, A10 to A12 of
`docs/security-review.md` are corrections of the plan, as written there.

## D16: Choices made while writing plan version 2 (confirmed by the owner)

- The SFTP worker is a child process per mount that calls `sandbox_init`
  (hexwerk #129 pattern), not an XPC service: XPC services run one instance
  per client, not per mount.
- Per-role rights through two Mach services (`files`, `control`), each with
  one pinned requirement; public API only.
- `ssh_auth_sock` dropped as well (independent review L1): S3 showed the
  launchd agent socket works; `IdentityAgent` covers other setups.
- Colliding names: none is shown (independent review M4), stricter than
  A8.
- Final mode of new files and of files replacing another user's file: 0644
  (temporary file 0600 during upload). Confirmed by the owner (2026-12-16).
- No ad-hoc builds: every bundle build is signed with the Developer ID, so
  no weaker requirement exists in any build. Deviates from the siblings'
  `SIGN_ID ?= -`.
- `doctor` checks the connection with an SFTP session only and runs no
  remote command (version 1 used `ssh <alias> true`).

## D17 — M1 notes (2026-12-16)

- CI workflows (V8) wait until the GitHub repository exists (D9). Until
  then `make lint test test-asan` runs locally before each commit.
- Symlink targets are shown only if every component passes NamePolicy, so
  a target cannot carry control or bidi characters into the Finder.
- `removeTree` checks each directory again with LSTAT before deleting its
  entries. SFTP v3 has no `openat`, so a swap by another user on the
  server between that check and the REMOVE stays possible (residual risk,
  plan section 2).
- Without `posix-rename@openssh.com`, replacing a file is LSTAT, REMOVE,
  RENAME: a short window without the target. OpenSSH servers announce the
  extension; the fallback is tested but not expected in practice.

## D18 — M2 notes (2026-12-17)

- V5 passed: the worker's `sandbox_init` profile works on macOS 27.2;
  probes for files, network, mach lookup, fork, exec, signals, process
  info and IOKit are all denied; no denials in normal operation.
- V3 passed: a descriptor passed with SCM_RIGHTS into the sandboxed worker
  can be written. The daemon never relays file data.
- Control channel: `AF_UNIX`/`SOCK_DGRAM` socket pair, one frame per
  datagram (a passed descriptor belongs to exactly one frame). BSD returns
  ENOBUFS instead of blocking when the receive queue is full; senders wait
  and retry for at most 30 s (found by the hostile worker tests).
- The daemon links FernwerkCore only, never SFTPKit; the worker protocol
  has its own strict codec in FernwerkCore.
- The CLI lives in `Contents/Helpers/fernwerk`, not `Contents/MacOS`:
  `Fernwerk` and `fernwerk` are one name on the case-insensitive APFS the
  plan's layout (4.3) overlooked. The app's SwiftPM target is
  `FernwerkApp` for the same reason; the bundle names it `Fernwerk`.
- XPC payloads are JSON of `Codable` value types (≤ 8 MiB), so no
  `NSXPCInterface` class allowlists are needed; descriptors travel as
  `FileHandle`.
- fernwerkd finds its worker next to itself with `proc_pidpath`: launchd
  passes `BundleProgram` as a relative argv[0].
- The XPC identity tests run against the installed daemon
  (`scripts/xpc-tests.sh`); an Apple Development certificate is not on
  this machine, so that refusal (A2) is covered by the requirement text
  only.
- Test host setup: the Fernwerk config did not exist, so it was created
  with one mount `test` → `<test host>:<test path>/fernwerk-test-<uuid>`
  (the only allowed directory), created for this purpose.

## D19 — M3 notes (2026-12-17)

- **V1 failed, accepted by the owner:** macOS 27.2 strips
  `com.apple.quarantine` from materialized files. Tested both ways: the
  attribute set on the fetched file (through the quarantine service; a
  sandboxed `setxattr` gets EPERM) and in the item's `extendedAttributes`.
  The code for it is removed. Remaining protection: no local exec bit,
  hidden packages, name and symlink policies (plan 9.3, 9.4).
- **Deleting requires the system's view to be current.** Found in the live
  V4 test: a refused recursive delete is retried later by the system; if
  the extension had re-listed the folder in between, the retry passed the
  known-children check and deleted a file the user never saw. Now every
  folder has a `tree` counter, raised whenever anything below it changes,
  and it is part of the folder's metadata version. `deleteItem` deletes
  only if `baseVersion` equals the current version; otherwise it answers
  `deletionRejected`, reports the subtree again and signals.
- **Creating never replaces.** Found in the live test: after
  `reimportItems` the system called `createItem` with `mayAlreadyExist`
  and no contents for dataless files; the extension uploaded empty files
  over the server's (test data only). Now: mkdir or exclusive upload only;
  with `mayAlreadyExist` an existing item of the same type is taken from
  the server (and its contents fetched); a non-empty file without contents
  is refused; `modifyItem` uploads nothing without a contents file.
- **Stable identifiers.** Schema changes migrate in place (`ALTER TABLE`);
  a new database (first use or a lost one) calls `reimportItems`, and the
  working set enumerates every known item. Dropping the database once gave
  every item a new identifier and the Finder showed each name twice.
- Manual refresh: the daemon writes a new generation to
  `Refresh/<mount>` in the app group and signals the working set; the
  extension keeps the last generation it handled in its database, because
  it may be started by that very signal.
- Replacing the app bundle unregisters the extension ("extension not
  found"); `make install-app` registers it again with `pluginkit -a`.
- In this shell `log` is a function; use `/usr/bin/log`.
- Independent review of the extension (data safety), fixed:
  version check and collecting the descendants happen in one locked step
  (`deletionPlan`); nothing in the subtree may be newer than the last
  working-set anchor the system enumerated changes from (it can be shown a
  folder version before the new children arrive); a refusal gives the
  folder a new version, so a retried old request fails again; a listing is
  applied only if the folder's tree counter is unchanged since it was
  requested (else a create or rename would be undone); folder enumerators
  report no changes, all changes go through the working set (a move would
  otherwise look like a deletion); without contents only an explicitly
  empty file is created; names are compared by bytes (NFC/NFD); a download
  does not write a row at a path renamed meanwhile; cancel maps to
  `userCancelled`; registry errors are logged private.
- Server dependency: a plain `SSH_FXP_RENAME` must not replace an existing
  target. OpenSSH keeps to that (link()); some other servers do a POSIX
  rename. Both the exclusive upload and rename without overwrite check the
  target with LSTAT right before, which narrows but cannot close the
  window on such servers.
- Residual risks kept (review): `removeTree` accepts an entry by type, size
  and mtime in seconds, so a file replaced within the same second with the
  same size is not noticed, and a swap between check and REMOVE stays
  possible (SFTP v3 has no `openat`). With `mayAlreadyExist` the server's
  file wins over unsynced local changes (only after a lost database).
- A refused deletion was retried by the system with backoff instead of
  the folder coming back locally; solved in D23.
- A request that could not be handed to a worker that had died unnoticed
  is repeated once on a new connection (it never reached the server);
  nothing else is repeated. Found by the ASan run, which made the race
  visible; it already existed in M2.
- M3 acceptance: domain mounted in the Finder; 5 GiB copied out in 252 s
  with progress and matching SHA-256; a file created on the server
  appeared 1 s after reopening its folder; escaping symlink, package
  directory and a bidi name hidden (daemon: 3 entries hidden); V1 see
  above; V2 (no dataless directory loop, enumeration works) and V6
  (refresh on open) passed. Cancel in the Finder is still to be checked by
  hand.

## D20 — M4 and M5 notes (2026-12-17)

- M4 acceptance (live against the test host): 5 GiB copied into the
  mount, SHA-256 of the server copy matches; the temporary file is
  `-rw-------` while it is written; a new file ends up 0644, an edited
  `0755` file keeps 0755; killing the worker during an upload leaves no
  partial target, the orphaned temporary file is removed on reconnect and
  the system's retry completes with a matching checksum; V4 see D19.
- The menu bar app uses AppKit (`NSStatusItem`, `NSMenu`) instead of
  SwiftUI's `MenuBarExtra`: the Command Line Tools have no SwiftUI macro
  plugins (`@State`, `@Observable` do not compile). The menu is built when
  it opens from one status call; no timers.
- "Run doctor" writes a script into a new 0700 directory under the user's
  temporary folder and opens it with Terminal; the mount name is a
  separate single-quoted argument after `--`.
- `fernwerk open` finds the domain folder by its
  `com.apple.file-provider-domain-id` attribute: the system names the
  folder (`Fernwerk-FernwerkTest` for the label "Fernwerk Test"), so the
  old label match never worked. The menu uses `getUserVisibleURL`.
- `fernwerk version` added (plan 10.1); the version is read from the
  enclosing app's Info.plist.

## D21 — M6 notes (2026-12-17)

- Partial reads (plan 9.8): a new worker request `readRange` reads one
  range of a file at the version the system asked for (size and mtime
  checked with FSTAT before and after) and writes it at its own offsets
  into a sparse file. Acceptance: the last 4 KiB of a 2 GiB log on the
  server came in 0.9 s with matching bytes; the local file used 16 KB.
- Read-ahead starts at 1 MiB and grows fourfold up to 256 MiB while a
  reader goes through the file in order. With a fixed 1 MiB a sequential
  read ran at about 1 MB/s, because each range costs LSTAT, OPEN and FSTAT
  round trips; with growth a 256 MiB file needs five ranges.
- Throughput (test link, noisy, about 25 MB/s): 1 GiB in 47 s through
  Fernwerk, 39 s and 43 s with `sftp get` right before and after (about
  15 % slower, within the 20 % of M6). The per-transfer request window was
  raised from 16 to 48 (the mount-wide cap of 56 data requests, plan 7.3,
  is unchanged); on this link it made little difference.
- Quick Look itself was not driven by hand; the acceptance used a reader
  that reads only the tail, which is what Quick Look does for a large log.

## D22 — M7 notes (2026-12-17)

- `make dist NOTARY_PROFILE=…` builds the signed app, notarizes and
  staples it, packs ZIP and DMG, signs, notarizes and staples the DMG,
  checks both with `spctl` and writes `SHA256SUMS`. First run: app and
  DMG accepted ("Notarized Developer ID") on this Mac. The check on a
  clean Mac (M7 acceptance) is still open.
- Notarization uses an App Store Connect team API key (role Developer) in
  a notarytool keychain profile; the key file is not in the repository.
- The protected CI release job (plan 13) follows once the GitHub
  repository exists (owner decision: no repository before v0.1).

## D23 — Refused deletes put the item back (2026-12-17)

- Cause: `deleteItem` answered a bare `NSFileProviderError(.deletionRejected)`.
  The header (NSFileProviderReplicatedExtension.h, deleteItem) says the
  system re-creates the item "based on the latest metadata available from
  the extension"; it takes that from
  `NSError.fileProviderErrorForRejectedDeletion(of:)`. Without it the
  system logged "doesn't indicate colliding item" and retried the delete
  with backoff. Every refusal (local version check, server refusal, mount
  root, read-only or permission refusal by the server) now carries the
  item's current state.
- Second cause, found in the live test: after the folder came back, a new
  delete of it was refused again although the Finder now showed
  everything. The system confirms a working-set anchor only by
  enumerating changes from it (D19), so the restored subtree stayed
  "unconfirmed" until the next signal, and each refusal touched it again.
  After a round that hands over changes, the working set is now signalled
  once more after 1 s; that round confirms the anchor, finds nothing new
  and does not signal again.
- A local refusal logs whether the base version was current and the
  confirmed and latest anchors (numbers only, no names).
- Live test (test folder only): folder with a seen and an unseen file on
  the server, deleted locally. Local refusal (old version) and server
  refusal (unknown child) both: server unchanged, folder back locally
  within seconds with both files; a second delete after the Finder showed
  both files went through.

## D24 — Sparkle updates and the About panel (2026-12-17)

- Owner decision: updates with Sparkle and the About panel as in hexwerk
  and lesewerk. This reverses the v1 non-goal "Auto-update (Sparkle)".
- Same pattern as lesewerk: Sparkle 2.11.0 from SwiftPM, embedded in
  `Contents/Frameworks` and re-signed inside out with the Developer ID (so
  library validation stays on, unlike hexwerk's ad-hoc period). SUFeedURL
  is the appcast of the latest GitHub release, signed with the EdDSA key
  shared with hexwerk and lesewerk (public half in Info.plist);
  SURequireSignedFeed and SUVerifyUpdateBeforeExtraction are on, system
  profiling off. Sparkle asks once whether to check automatically.
- Only release builds update: `make dist UPDATES=1 BUILD=<n>` sets
  FernwerkUpdates; other builds have no updater and the menu item is
  disabled. `make dist` refuses UPDATES=1 with build number 1 and writes
  `dist/appcast.xml` (scripts/appcast.sh, from hexwerk) for the release.
  Signing the appcast with the keychain key was tested locally.
- The Fernwerk app runs without a sandbox, so Sparkle's own installer runs
  directly (no installer launcher or downloader service settings).
- An update swaps the whole bundle, which unregisters the extension and
  leaves the old fernwerkd running. On the first launch of a new build
  (CFBundleVersion and commit) the app runs `pluginkit -a` for its
  extension and `launchctl kickstart -k` for the daemon. Not yet tested
  with a real Sparkle update; the first update after v0.1 has to check it.
- About panel: version, build number and commit, short description,
  repository link, license, bundled libraries and a link to
  THIRD_PARTY_NOTICES.md at the build's commit (new file, also copied into
  the app's Resources with LICENSE).
- `make install-app` quits the running app first; `open` did not restart
  it, so the old code kept running.
- App icon (owner choice): the siblings' style, a folder outline with
  "ssh://"; at 16 and 32 points (up to 64 pixels) "~/", because the longer
  text is unreadable there. `make icon` renders it from
  Resources/icon/logo.swift; AppIcon.icns is committed.

## D25 — Cancelling and pausing transfers (2026-12-17)

- Finder copies into a File Provider folder end at once; the upload runs
  later in the background, and the Finder offers no cancel for it.
  Deleting the file did not cancel the upload either: the system uploaded
  all 2 GiB (about 10 minutes to a home server) and deleted the file afterwards.
  The big providers have no cancel either: Microsoft tells OneDrive users
  on the Mac to delete or move the file or to pause syncing; iCloud users
  turn iCloud Drive off.
- "Cancel transfer" (menu, `fernwerk cancel <id>|--all`): the daemon gives
  every transfer a random token; the control service (signed app and CLI)
  cancels by token and marks the transfer stopped. The extension answers a
  stopped create with `excludedFromSync`: the upload ends for good, the
  file stays on the Mac, not synced, until its metadata changes (header of
  NSFileProviderErrorExcludedFromSync). A first version answered
  `userCancelled`, and the system restarted the upload at once.
- Never for an upload that replaces a file: after `excludedFromSync` the
  system issues `deleteItem` for the item, which for an existing file
  would delete it on the server. Such transfers are not cancellable
  (`TransferStatus.cancellable`, refused by the daemon, no menu entry).
- Found on the way, fixed: renaming an existing item to a refused name
  answered `excludedFromSync`, and `invalidPath` was mapped to it for
  every call, with the same deleting consequence. Now a refused rename is
  answered with the server's name (the system renames it back) and
  `invalidPath` maps to `cannotSynchronize`; `excludedFromSync` is used
  only by `createItem`.
- "Pause syncing" (menu per mount, `fernwerk pause|resume <name>`):
  `NSFileProviderManager.disconnect` (not temporary, the Finder shows the
  reason) and `reconnect`; the mount's running transfers are cancelled as
  the system would, so they restart after resuming. Status shows paused
  from `NSFileProviderDomain.isDisconnected`.
- Reports of other providers say the system re-sends `createItem` for
  excluded items when the extension restarts (Tide #120); harmless here,
  the user cancels again or deletes the file.
- Live tests on a home server: cancel of a new 1 GiB file → no new upload within
  60 s, file local only, not on the server, no temporary file; pause
  during a 50 MiB upload → transfer gone, status paused, nothing for 20 s;
  resume → upload restarted and completed with the full size; renaming the
  synced file to a name with a control character → renamed back locally,
  file unchanged on the server. Test files removed.

## D26 — Security audit before v0.1 (2026-12-17)

Four independent reviewers, read-only, one per trust boundary (A: SFTP
parsing and worker, B: daemon and XPC, C: File Provider extension and item
database, D: app, CLI, build, release). Every finding was checked at the
code before a change. Nothing critical. Fixed, each with a test where one
is possible:

- **A1 (high) symlink target left the mount.** `SymlinkPolicy` split the
  target with `String.split`, by characters: a "/" after a Unicode prepend
  character (U+0600 and others) does not separate, so `x<U+0600>/..` stayed
  one component, and the absolute branch checked no names at all. With a
  second link `x<U+0600>` → `.` the local link resolved outside the domain
  folder, anywhere under `~/Library/CloudStorage`. Now split at the byte
  0x2F (`PathPolicy.split`), also in `PathPolicy.components`, and every
  component of an absolute target is checked by `NamePolicy`. The same
  mistake in `ItemDatabase.move` (C2: descendants of a renamed folder lost
  their slash, so later uploads and deletes went to a wrong path) and in
  `RemoveTree.isPlainName` (A10). Rule: paths are split and measured in
  bytes or scalars, never in characters.
- **A2 (high) sizes from the server.** A size of 2^63 or more crashed the
  extension (trapping `Int64(...)`), and one extension process serves all
  mounts. The daemon now hides such entries and ends a session whose worker
  reports impossible progress.
- **A3 double CLOSE.** After a successful CLOSE a failing rename closed the
  handle again; OpenSSH reuses handle numbers at once, so that closed the
  handle of another transfer, whose writes then went into a third file. A
  handle is now closed exactly once.
- **A4, A5 listings.** Frames are cut by size as well as by number and go
  out while the links are read: a folder with many long links no longer
  ends the worker ("frame too large") or runs into the 45 s watchdog.
- **A6 descriptors.** A datagram with more descriptors than the control
  buffer held left them open in the daemon (256 are its limit). The buffer
  now takes all a datagram can carry, and all are closed.
- **A8** error messages are cut in bytes, as the receiver counts.
- **B1 transfer table.** A transfer is entered before its task starts; a
  second request with the same id never runs and cannot remove the first
  one's entry (which made it invisible and impossible to cancel or pause).
  Mount names in the table are valid names only.
- **B2** a cancel that arrives while the mount is still connecting is no
  longer lost (the upload ran to the end before).
- **B4** the files listener's role is set before it accepts connections.
- **B5** `activated.json` is filtered by the name and alias rules (a key
  such as `../x` reached `removeItem` paths).
- **B6, B7** a closed session stays closed and ends a connection that
  finishes later; a running request keeps the session from the idle close
  (transfers over 10 minutes were cut off).
- **B8** a failing `ssh -G` no longer removes domains and databases; only
  an alias that is positively not defined deactivates a mount.
- **B12** `Spawn` copies its sources above the target numbers first.
- **C1 modifyItem and noSuchItem.** The header says the system then deletes
  the local item. With changed contents the extension now lists the folder
  again and answers with a transient error, so the deletion reaches the
  system through the working set, where local changes survive as a
  conflict. Not yet confirmed live.
- **C3** a listing is not applied if the folder's path changed since it
  was requested.
- **C4** deleteItem refuses a folder that is not empty unless the system
  passed the recursive option (header of deleteItem). Not yet confirmed
  live.
- **C6, C7, C11** busy timeout for the database and its journal removed
  with it; a database error in deleteItem is no longer "unknown item"; an
  item fetched during a rename is returned in its current state.
- **D1, D3, D5 Sparkle.** `SUSignedFeedFailureExpirationInterval` 0 (an
  unsigned feed was accepted after 20 days of failures, and an update on
  its code signature alone), `SURequireFeedBundleIdentifier` with the
  identifier in the appcast (the EdDSA key is shared with the siblings),
  `SUAllowsAutomaticUpdates` false. SECURITY.md claimed that an update
  must carry the team's Developer ID signature; Sparkle does not enforce
  that, and the text now says so.
- **D2, D4 CLI.** The tool finds itself with `proc_pidpath`, not argv[0]
  (which resolved against the working directory); `open` takes only a real
  folder that is no package.
- **D6, D8 release.** `make dist UPDATES=1` needs a clean tree at the tag
  `v<version>`; the commit in the bundle is marked `-dirty` otherwise;
  `make app` removes packed artifacts of earlier builds; `appcast.sh`
  checks the key against `SUPublicEDKey` and verifies the signed feed.

Left for the owner (not changed):

- B3: activation binds the alias name, not where it points; a changed
  `HostName` in the ssh config takes effect without a reload.
- B9, B10: `LogLevel` is not pinned (a server banner can look like a
  message of the local ssh); the jump host of a ProxyJump reads the normal
  config, so a `ControlMaster auto` there creates a socket. Both from the
  documentation, not tested.
- C5: `.failed` and `.refused` become `cannotSynchronize`, which is final
  for create and modify until the file changes; transient would mean
  uploading again and again.
- D7: lab host names, the user name and an internal address in tests and
  docs, before the repository is published.
- D1: whether the EdDSA key stays shared between the three apps.
- Low, open: C8, C9 (paging of changes and of enumeration), C10
  (`mayAlreadyExist` without contents), C12, A7 (no upper bound for a
  download), A9 (more invisible characters), B11 (limits per connection).
- Live test on a home server, 2026-12-17: C1 passed (local changes to a file and
  to a folder removed on the server were uploaded again, nothing lost).
  The refused delete of a folder with new server contents came from the
  D23 version check, not from the new non-recursive branch; the folder
  and its server file came back. That branch is still untested live.
- Usability, open: a folder deleted within about 30 seconds of its
  creation is refused (D23, working set not yet confirmed) and comes
  back. Safe, but surprising.

## D27 — Owner decisions on the audit findings (2026-12-17)

The owner went through the open items of D26 one by one.

- **B3, done.** Activation binds the alias's target, `user@hostname:port`
  from `ssh -G`. A changed target keeps the mount and its domain but makes
  it inactive until `fernwerk reload`; status says so. The session checks
  the target again right before each connection. State from before this
  adopts the current target once.
- **B9, done.** `LogLevel=ERROR` is pinned: a server's banner no longer
  reaches status and doctor.
- **B10, done.** Aliases with ProxyJump or ProxyCommand are refused. The
  jump connection would run without the pinned options. Can be widened
  later to one hop built by Fernwerk itself.
- **D1, unchanged.** The EdDSA key stays shared with hexwerk and lesewerk
  (SECURITY.md says so).
- **C5, middle way.** Failed uploads stay final (`cannotSynchronize`), but
  a manual refresh (`fernwerk refresh`, menu "Refresh") calls
  `signalErrorResolved` for `cannotSynchronize` and `insufficientQuota`,
  so the system tries them again. Never for `excludedFromSync`, which would
  delete items on the server.
- **The 30-second refusal.** Its cause was not the server: the system's
  base version of a folder was old, because its own creates gave the
  folder a new version that it only took from the working set at its next
  poll. The daemon already compares the server with the known state before
  any delete. The fix is a coalesced working-set signal after every create,
  modify and delete of the system's own. The live test found a second
  cause: `rm -rf` deletes the children first, each raising the folder's
  tree counter, and then the folder with its earlier version.
  A first fix left the tree counter out of the version comparison, on the
  claim that `confirmed` covers the subtree. **The independent review of
  D27 refuted that:** `confirmed` says a change arrived, not that it was
  the basis of the request; the children are not compared by version; and
  `touch` gives a folder its new version only through the counter, so an
  old request retried after a refusal would have been accepted and could
  delete server contents the user never saw. Replaced the same day,
  before any release: a second counter `seen` is the folder's version. It
  rises with everything `tree` rises with, except the system's own
  accepted deletes below the folder; `tree` stays for stale listings.
  Live test on a home server: folders created and deleted one second
  later, five times in a row, then the test folder itself; no refusal.
- **Review of D27, further fixes:** a takeover on reimport also needs the
  same modification time, not only the same size; a reload that accepts a
  new target renews the session; a proxy or a missing target makes a mount
  wait instead of removing it (often a proxy only in some networks); a
  name too long to keep refuses a recursive delete instead of failing it;
  cleanup events only for the files asked for; Japanese variation
  sequences and the three tag flags are allowed again. A missing config
  file no longer removes active mounts (editors that delete and rewrite);
  an empty `mounts` list does.
- **Accepted:** after `signalErrorResolved` an old failed upload can
  replace a newer server version, as every upload does (last writer
  wins). The soft hyphen U+00AD and the Mongolian selectors stay refused:
  they are invisible and make two names look the same.
- **D7, done for the tree.** Lab host names, addresses, the user name and
  home paths are replaced by placeholders (`example-host`, `192.0.2.10`,
  `/home/user`). **Before the first push**, the history must be rewritten
  once (file contents and commit messages) and re-signed; until then it
  still contains them.
- **Low findings, all fixed:** A7 (downloads bounded by free space), A9
  (invisible characters by Unicode property, emoji presentation selector
  allowed), A11 (APFS folds of U+1C80–U+1C88, long names dropped early,
  interim frames must move on), B11 (64 files connections and 1024
  requests overall, progress at most ten a second, config read without
  blocking and only as a regular file), C8, C9, C10, C12, the upload into
  a renamed folder, and old temporary files (C14). The `changed_at`
  migration stays as it is: no version was shipped before it.
- **Second review (of the `seen` counter):** no way found to delete
  unseen contents; every path that raises `tree` raises `seen`, except
  the system's own accepted deletes. Fixed from it: a recursive delete
  that finds something below vanishing meanwhile is refused instead of
  reported as success; the schema migration runs in one transaction;
  cleanup events count each path once. Left: a listing applied between
  the server delete of a child and its database removal can make the
  following folder delete refused once (safe, the folder comes back).

## D28 — Public repository and release process (2026-12-17)

- **History rewritten before the first push** (owner decision D27): host
  names, addresses, paths and the login name of the owner's servers were
  replaced in every commit by placeholders (`example-host`, `192.0.2.10`,
  `/home/user`, `alice`), the commit messages too. The final tree did not
  change; all commits were signed again.
- **Set up like hexwerk and lesewerk:** MIT license, SECURITY.md with
  private vulnerability reporting, GOVERNANCE.md (issue first, pull request,
  review, squash merge), CONTRIBUTING.md, Code of Conduct, issue and pull
  request templates, CODEOWNERS, Dependabot. `main` requires a pull request
  and the checks `build-test` and `address-sanitizer`, also for admins;
  only the maintainer may create `v*` tags.
- **CI on `xcode-27` runners** (macOS 27, Apple silicon), the only GitHub
  image with the macOS 27 SDK. CI builds no app bundle, as bundles are
  signed only with the Developer ID (plan 13); it builds the extension with
  `make provider` and the release executables.
- **Releases in the protected `release` environment:** the signing
  secrets live only there, only `v*` tags may use it and the maintainer
  approves each run. The Sparkle key reaches only the appcast step
  (`APPCAST=0` for `make dist`). Releases carry an SPDX SBOM, build
  provenance (also as `.intoto.jsonl`) and an SBOM attestation.
- Homebrew cask `thomas-schreck/tap/fernwerk` (added after 0.1.0); the release workflow updates it with a deploy key of its own, like lesewerk. OpenSSF Best Practices: passing (project 18320).

## D29 — Deleting large folders (2026-12-28)

- **Progress.** A recursive delete sent nothing until its end, so the 45 s
  watchdog ended the session in the middle of a large folder, with a part of
  it deleted. The worker now reports its steps once a second (`.progress`,
  checked by the daemon like that of a transfer).
- **Frame size.** The list of known children (up to 10,000 paths) could
  exceed the 1 MiB frame, which ended the session for all requests. Paths
  are now sent sorted and without the prefix shared with the one before; the
  request has a new number (13), so an old and a new binary never misread
  each other. What still does not fit is refused before sending: the folder
  comes back and the session goes on.

## D30 — Small findings of the code audit (2026-12-28)

- **Progress in order.** Chunks of a transfer finish in parallel, and the
  value was sent after the lock was released, so a smaller one could follow
  a larger one; the daemon then ended the session ("progress went back").
  It is now sent under the lock.
- **Time limits.** `fsync` gets 75 s instead of the 30 s of metadata, just
  below the daemon's 90 s for a transfer without a frame. More would need a
  sign of life during the wait, and OpenSSH's sftp-server answers nothing
  else meanwhile, so another request of the mount still ends the session
  after its 30 s. A fifth transfer now waits in the daemon and is sent when
  one of the four ends; in the worker it was silent, and the watchdog ended
  the session.
- **ssh options.** `VerifyHostKeyDNS=no` (with `yes`, ssh trusts a signed
  SSHFP record without a known_hosts entry) and
  `GSSAPIDelegateCredentials=no` are pinned. `ProxyCommand=none` and
  `ProxyJump=none` too: they change nothing for aliases that pass the check
  of B10 (D27), but hold if the config changes between it and the
  connection. `ssh -G` runs without them, so a proxy is still seen and
  refused.
- **Packages.** `.workflow`, `.saver` and `.scptd` folders are hidden like
  those of D13. Flat files that act when opened (`.terminal`, `.pkg`, disk
  images) stay visible: D13 is about folders, D19 accepted the missing
  quarantine, and any list of such types would be incomplete. SECURITY.md
  claimed more than that and now names them.
- **ssh's stderr.** After the worker's `ready` every line counts as remote
  output, and none is read as an authentication problem: the server can
  write to the same stream. The price is that ssh's own last words on a
  lost connection are labelled remote as well. Before `ready` the two can
  still not be told apart for sure.
- **Replace without `posix-rename`.** If the rename fails after the old
  file was removed, the temporary file stays, since it is the only copy on
  the server. The daemon forgets its name before the REMOVE, so it is
  neither hidden nor cleaned up on the next connection.
