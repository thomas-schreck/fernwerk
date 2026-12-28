<p align="center"><img src="Resources/icon/README-icon.png" width="96" alt=""></p>

# Fernwerk

[![CI](https://github.com/thomas-schreck/fernwerk/actions/workflows/ci.yml/badge.svg)](https://github.com/thomas-schreck/fernwerk/actions/workflows/ci.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/thomas-schreck/fernwerk/badge)](https://scorecard.dev/viewer/?uri=github.com/thomas-schreck/fernwerk)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/18320/badge)](https://www.bestpractices.dev/projects/18320)

Fernwerk shows remote directories in the macOS Finder sidebar, reached over
SFTP. It is a File Provider extension, a background daemon and one
sandboxed SFTP worker per mount. There is no FUSE, no kernel extension and
no SSH or crypto code of its own. Every connection goes through the
system's `/usr/bin/ssh`, so `~/.ssh/config`, the ssh-agent (including Secure
Enclave keys) and `~/.ssh/known_hosts` work as in the terminal.

Security comes first; see [SECURITY.md](SECURITY.md) for the threat model
and the limits.

## Requirements

- macOS 27 on Apple silicon.
- A key in your ssh-agent for each server, and a `Host` alias for it in
  `~/.ssh/config`. Fernwerk never asks for passwords (`BatchMode=yes`).
- The server's host key in `known_hosts`: log in once with `ssh <alias>`
  in a terminal and confirm the key there. Fernwerk never accepts a new or
  changed host key (`StrictHostKeyChecking=yes`).

## Install

With [Homebrew](https://brew.sh):

```sh
brew tap thomas-schreck/tap
brew trust thomas-schreck/tap      # Homebrew asks before using third-party taps
brew install --cask thomas-schreck/tap/fernwerk
```

Or download `Fernwerk-<version>.dmg` from the
[latest release](https://github.com/thomas-schreck/fernwerk/releases/latest).
To check that it was built by this repository's release workflow:
`gh attestation verify Fernwerk-<version>.dmg -R thomas-schreck/fernwerk`.

1. Open the DMG and drag Fernwerk to Applications (Homebrew does this).
2. Start Fernwerk once from Applications. This registers the background
   service (`fernwerkd`) and creates an empty config file. Approve it in
   System Settings → General → Login Items & Extensions if macOS asks.
3. Turn Fernwerk on in System Settings → General → Login Items &
   Extensions → File Providers.
4. Optional: `~/Applications/Fernwerk.app/Contents/Helpers/fernwerk
   install-cli` links the `fernwerk` command into `~/.local/bin`.

After that, Fernwerk starts at login without opening the app; the menu bar
icon is optional ("Start at login" in its menu).

## Configuration

`~/.config/fernwerk/settings.json` (or `$XDG_CONFIG_HOME/fernwerk/`):

```json
{
  "mounts": [
    {
      "name": "logs",
      "host": "webserver",
      "path": "/var/log/myapp",
      "label": "Webserver logs",
      "read_only": true
    }
  ]
}
```

| Key | Meaning |
|---|---|
| `name` | 1 to 32 characters `a-z`, `0-9`, `-`; identifies the mount |
| `host` | A `Host` alias from `~/.ssh/config` (no user@, no options) |
| `path` | Absolute path on the server; the mount root. Default: the login directory |
| `label` | Name in the Finder sidebar (optional) |
| `read_only` | `true` refuses every change (optional, default `false`) |

A new mount, or a changed host, becomes active only after
`fernwerk reload` (or "Reload config" in the menu). Until then it is shown
as pending. This keeps a changed config file from silently connecting to a
new host.

## SSH options Fernwerk sets

Command-line options win over `~/.ssh/config`, so these always apply:

```
-T -o BatchMode=yes -o ControlMaster=no -o ControlPath=none
-o StrictHostKeyChecking=yes -o VerifyHostKeyDNS=no -o UpdateHostKeys=no
-o ForwardAgent=no -o GSSAPIDelegateCredentials=no
-o ForwardX11=no -o ForwardX11Trusted=no
-o ClearAllForwardings=yes -o Tunnel=no
-o PermitLocalCommand=no -o RemoteCommand=none -o RequestTTY=no
-o ProxyCommand=none -o ProxyJump=none
-o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ConnectTimeout=20
-o LogLevel=ERROR
-s -- <alias> sftp
```

Everything else comes from your ssh config: User, HostName, Port,
IdentityFile, IdentityAgent, ciphers, known_hosts files. An alias with
`ProxyJump` or `ProxyCommand` is refused: the connection to the jump host
would run without these options.

## Using it

- Folders refresh when you open them; nothing polls the server.
  `fernwerk refresh` (or "Refresh" in the menu) re-reads every folder the
  Finder has seen.
- Deleting is immediate and permanent; there is no trash. A folder is
  deleted only if it contains exactly what the Finder showed you; if
  someone added a file on the server meanwhile, the delete is refused.
- Writing replaces a file through a temporary file (`.fernwerk-….part`,
  mode 0600) and a rename, so a broken transfer never leaves a half-written
  file. The last writer wins; there is no conflict detection. (On a server
  without the `posix-rename` extension, which OpenSSH has, the old file is
  removed first. If the rename then fails, the `.part` file stays and holds
  the new contents.)
- New files get mode 0644 on the server, whatever its umask says: everyone
  with access to the folder there can read them. A file you replace keeps
  its mode if it was yours, otherwise it becomes 0644 too.
- Copying into a Fernwerk folder finishes at once in the Finder; the upload
  runs afterwards in the background (the menu shows it). "Cancel transfer"
  in the menu (or `fernwerk cancel <id>`) stops the upload of a new file:
  the file stays on your Mac, marked as not synced, until you change it.
  Uploads that replace a file cannot be cancelled. "Pause syncing" stops
  every transfer of a mount until you resume it.
- macOS keeps local copies of files you opened and evicts them when space
  is needed. They are on your disk: use FileVault.

## Updates

Fernwerk checks for updates with Sparkle and asks before installing one
("Check for Updates…" in the menu). Updates are signed; see SECURITY.md.

## Troubleshooting

```
fernwerk status      mounts, connection state, last error, transfers
fernwerk cancel ID   cancel a transfer (--all for every one)
fernwerk pause NAME  pause syncing a mount (fernwerk resume NAME)
fernwerk doctor      config, agent, ssh -G values, SFTP session check
fernwerk log -f      Fernwerk's log
```

`fernwerk doctor <mount>` shows the effective ssh settings and which
options Fernwerk overrides, and opens a test session (no remote commands).

## Limitations

- SFTP only, with key authentication through the ssh-agent.
- Symlinks are shown only if they point inside the mount; others are
  hidden. Package directories (`.app`, `.workflow` and similar) are hidden;
  you cannot start applications from a mount.
- Names with control, bidi or zero-width characters, names that collide
  with another name in the Finder's eyes, and names over 255 bytes are
  hidden.
- Files never get the executable bit locally, whatever the server says.
- macOS removes the quarantine attribute from files in File Provider
  folders, so Gatekeeper does not ask before you open a downloaded
  document (SECURITY.md).

## Uninstall

1. Remove the mounts from `settings.json` and run `fernwerk reload`. This
   removes the Finder locations; macOS keeps files that were not uploaded
   yet in a separate folder instead of deleting them.
2. Quit Fernwerk from its menu and delete Fernwerk.app.
3. Optional: remove `~/.config/fernwerk` and
   `~/Library/Group Containers/BZ2FAUGS9B.de.schreck-thomas.fernwerk`.

## Building

Command Line Tools only, no Xcode:

```
make test lint
make app SIGN_ID="Developer ID Application: …"
make install-app SIGN_ID="…"
```

Every bundle build is signed with a Developer ID: the File Provider and the
app group need the Team ID, and there is no ad-hoc mode. The design is in
[docs/plan.md](docs/plan.md), decisions in
[docs/decisions.md](docs/decisions.md). How to contribute:
[CONTRIBUTING.md](CONTRIBUTING.md) and [GOVERNANCE.md](GOVERNANCE.md).

## License

MIT, see [LICENSE](LICENSE). Third-party licenses:
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
