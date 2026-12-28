# Security

Fernwerk connects your Mac to servers you have SSH access to. This file
says what it protects, against whom, and what it cannot protect. The full
design is in [docs/plan.md](docs/plan.md) (sections 3 to 9); decisions and
test results are in [docs/decisions.md](docs/decisions.md).

## Reporting a vulnerability

Please **do not open a public issue.** Report privately via GitHub:
**Security → Report a vulnerability** in this repository (private
vulnerability reporting), or by mail to tom@schreck-thomas.de.

Include the affected version or commit, the steps or the server behaviour
that trigger the problem, and what you observed. Replace real host names
and paths with placeholders. You will get an answer within a week. Fixes
are developed in a private advisory and published together with it once a
release is available. Reporters are credited unless they prefer otherwise.

## Supported versions

Only the latest release and `main` receive security fixes.

## What is protected

1. **Your SSH access** to every host in `~/.ssh/config` through the
   ssh-agent. Fernwerk must never become a path from one server to another
   host, and must not weaken Touch ID confirmation of agent keys.
2. **Your Mac**: files outside the Fernwerk folders, and code execution.
3. **Your files on the servers**, including those outside the mount root.
4. **The Developer ID signing key** and the **Sparkle EdDSA key**, both
   shared with other apps of the same owner.
5. **Availability**: the Finder must not hang.

## Attackers and defences

| Attacker | Main defence |
|---|---|
| A malicious or compromised server sending arbitrary SFTP replies | SFTP is parsed only in `fernwerk-sftp`, one process per mount, sandboxed (`deny default`) before it reads any input. The daemon checks every reply again: names, symlink targets, types, counts, sizes |
| Other users on a shared server with write access to a mounted folder | Temporary files created exclusively with mode 0600; never writing into an existing file; recursive delete that never follows symlinks and deletes only what the Finder showed you; symlinks pointing outside the mount are hidden |
| Malicious file contents or names | No local executable bit on files; package directories (`.app` and similar) hidden; names with control, bidi or zero-width characters hidden; colliding names hidden |
| Local processes using Fernwerk's background service | Two XPC services, each accepting only Fernwerk's own signed components by identifier and Developer ID certificate; all policy enforced in the daemon |
| A compromised Fernwerk component | Separate rights per role; the daemon enforces mount roots, read-only mounts and delete rules |
| Other software running as you | Fernwerk adds no new way in: no ControlMaster socket, no agent forwarding |
| Network attacker | OpenSSH with `StrictHostKeyChecking=yes`; Fernwerk never accepts a new or changed host key |

Out of scope: root on the Mac, a compromised OpenSSH or macOS, and malware
that already runs as you outside a sandbox and uses the agent socket
directly.

## SSH

Every connection is the system's `/usr/bin/ssh`, started with an argument
list (never a shell) and these options, which win over `~/.ssh/config`:
`BatchMode=yes`, `ControlMaster=no`, `StrictHostKeyChecking=yes`,
`VerifyHostKeyDNS=no`, `UpdateHostKeys=no`, `ForwardAgent=no`,
`GSSAPIDelegateCredentials=no`, no X11 or port forwarding, no proxy or jump
host, no local or remote commands, no TTY. The host is always a `Host` alias from
your config, passed after `--`. Fernwerk stores, logs or transmits no
credentials and no host keys.

## Updates

The app updates itself with [Sparkle](https://sparkle-project.org), as
hexwerk and lesewerk do. It reads the appcast of the latest GitHub release
and installs an update only after asking (automatic installation is off).
Appcast and update are signed with an EdDSA key whose public half is in
`Info.plist`. The app never accepts an unsigned appcast
(`SURequireSignedFeed` with `SUSignedFeedFailureExpirationInterval` 0; the
same setting ends Sparkle's fallback of accepting an update on its code
signature alone), the appcast must name this app
(`SURequireFeedBundleIdentifier`), and the update is checked before it is
unpacked (`SUVerifyUpdateBeforeExtraction`). Sparkle runs only in the menu
bar app; the daemon, the SFTP workers and the File Provider extension have
no part in it. Only release builds check for updates.

Accepted: **the EdDSA key alone decides what is an update.** Sparkle checks
that the new bundle's code signature is valid, not that it is the Developer
ID of Team `BZ2FAUGS9B`. Whoever holds the EdDSA key and can change the
appcast (the GitHub releases) can ship any validly signed app to every
installation. The key is shared with hexwerk and lesewerk, so a leak
affects all three.

## Supply chain

- **Dependencies:** Sparkle (updates, in the menu bar app only) and Swift
  Argument Parser (command line tool), pinned in `Package.resolved`.
  Dependabot proposes updates for them and for the GitHub Actions.
- **Pinned actions:** workflows reference actions by commit SHA and check
  out without persisted credentials.
- **Releases:** only the maintainer can create `v*` tags (repository
  ruleset). The release workflow runs in the `release` environment, which
  holds the signing secrets, accepts only `v*` tags and waits for the
  maintainer's approval. Release artifacts carry build provenance
  attestations, also attached as `Fernwerk-<version>.intoto.jsonl`:

  ```sh
  gh attestation verify Fernwerk-<version>.dmg -R thomas-schreck/fernwerk
  ```
- **SBOM:** every release ships `Fernwerk-<version>.spdx.json`, an SPDX 2.3
  SBOM generated by `scripts/sbom.py`, attested for the DMG and ZIP:

  ```sh
  gh attestation verify Fernwerk-<version>.dmg -R thomas-schreck/fernwerk \
    --predicate-type https://spdx.dev/Document/v2.3
  ```
- **Checks on every change:** build and tests, tests under the Address
  Sanitizer, CodeQL (security-extended), nightly fuzzing of the decoders.
- **OpenSSF Scorecard:** `.github/workflows/scorecard.yml` scores the
  repository's supply-chain practices weekly and on every push to `main`;
  results are on [scorecard.dev](https://scorecard.dev/viewer/?uri=github.com/thomas-schreck/fernwerk)
  and in code scanning.

## Residual risks

These are known and accepted:

- **Symlink swaps on the server.** SFTP version 3 has no `O_NOFOLLOW` and
  no `openat`: the server follows symlinks in intermediate path
  components. A co-user who can replace a directory with a symlink between
  two Fernwerk requests can redirect one request. Fernwerk narrows the
  window (checks right before each step) but cannot close it. The same
  applies between the last check and the final step of a recursive delete.
- **A file changed within the same second.** A recursive delete accepts an
  entry by type, size and modification time in seconds; a file replaced
  in the same second with the same size is not noticed.
- **Servers whose plain rename replaces.** Creating never replaces an
  existing file: Fernwerk relies on `SSH_FXP_RENAME` refusing an existing
  target, as OpenSSH does. On servers that replace instead, Fernwerk's
  extra check right before narrows but cannot close the window.
- **A compromised worker** controls its own mount's SFTP channel, so it can
  do anything your account can do on that one server. It cannot reach the
  Mac or other hosts.
- **A compromised File Provider extension** can use every mount within the
  daemon's rules. One extension process may serve all mounts, so binding a
  connection to one mount is not enforceable.
- **No quarantine.** macOS removes the `com.apple.quarantine` attribute
  from files in File Provider folders, so Gatekeeper does not ask before a
  downloaded document is opened. Files never get the executable bit and
  package directories are hidden, so applications and plain executables do
  not start from a mount. **This does not cover files that another program
  acts on when you open them:** a `.terminal` file can run commands in
  Terminal, a flat `.pkg` opens the Installer, a disk image or an archive
  can contain programs. Such files are shown. Open them only if you trust
  everyone who can write to that folder.
- **New files are readable on the server.** They get mode 0644, not what
  the server's umask says; during the upload the file has 0600.
- **Local copies.** Files you open are cached on your disk (and included
  in Time Machine). Use FileVault.
- **Homoglyphs.** Names that only look like other names are not detected.
- **Last writer wins.** There is no conflict detection between you and
  other users of the same files.
