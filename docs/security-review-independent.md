# Fernwerk plan: independent security review

Reviewer: independent (did not read other reviewers' notes). Input: `plan.md` only, plus OpenSSH man pages on this Mac and Apple developer sources.

Overall verdict: the basic architecture holds up. The extension is sandboxed with no network, all SSH goes through the system ssh, nothing secret is stored, paths cross the boundary instead of local file paths, and peer checks run in both directions. The design-level problems sit at three edges the plan does not model:

1. The remote side is a **multi-user server**: other users and root on it are attackers, not only a "malicious server".
2. The local Mac executes or follows whatever the remote side hands it: symlinks, exec bits, missing quarantine.
3. The trust boundary "same Team ID" is wider than Fernwerk, and the boundary "Touch ID per use" is weaker than it looks.

The plan also contains one factually wrong statement about OpenSSH option precedence (6.1). Several fixes depend on that statement being corrected.

---

## 1. Assets and attacker model

### Assets
| # | Asset | Why it matters |
|---|---|---|
| A1 | User's SSH authority: the agent with Secure Enclave keys, plus open authenticated connections | ~30 hosts, including home-lab servers with admin access. One authenticated channel is worth more than any file |
| A2 | Integrity and availability of data on the shared university file server, the user's own files and colleagues' files | First real mount. Delete is permanent and there is no trash |
| A3 | Confidentiality of server data: student or research data, grades | Exposed through local copies on the Mac and through temp files on the server |
| A4 | Integrity of the local Mac: code execution, overwriting local files | The extension materialises remote content locally |
| A5 | The Developer ID signing identity (Team ID) | Shared with two other apps. It is the root of every XPC trust decision |
| A6 | The user's server accounts and home directories, reachable through Fernwerk as the user's uid | Confused-deputy target for other server users |

### Attackers
| # | Attacker | In plan's threat model (sec. 10)? |
|---|---|---|
| T1 | Malicious or compromised server (root on the server) | yes, "malicious server" |
| T2 | **Other unprivileged users on the shared file server** who have write access to shared or group directories inside the mount, or to parent directories | **missing**. They are weaker than T1 but far more likely, and they can mount race attacks against the user's uid on the server |
| T3 | Local process without a valid code signature trying to use the Mach service | yes |
| T4 | Compromised extension | yes |
| T5 | **Compromised sibling app with the same Team ID** (hexwerk parses hostile binaries and runs user scripts) | **missing** |
| T6 | **Same-uid local malware**, unsandboxed, without a Team signature. It cannot pass XPC checks, but it can use Unix sockets and files in ~/Library | **missing**. The plan implicitly treats it as "game over anyway". With Touch ID gated keys it is not: Fernwerk can *lower* the bar (H4) |
| T7 | **Supply chain / CI attacker**: malicious PR to the open-source repo, compromised GitHub Action, theft of the signing certificate or notary key | **missing** |
| T8 | Network attacker | covered by SSH and host key checking, as long as host key policy is not weakened (M3) |
| T9 | **Local sandboxed or foreground apps the user runs on mounted files** (an editor following a symlink, Finder double-click) | **missing**. This is the delivery path for T1 and T2 into A4 |

---

## 2. Findings

Severity reflects impact × likelihood for this owner's setup (shared university server, admin home-lab hosts, Secure Enclave keys).

### C1 (Critical, pending one verification). Remote content can execute locally without Gatekeeper: quarantine, exec bits, bundles
- **Section:** 8.2 (fileSystemFlags "display only", contentType by extension), 8.6 fetchContents, 10.
- **Attack (T2 or T1):** another user on the shared server drops one of these into a shared folder the professor mounts:
  - `Results.command` (mode 0755), or
  - a directory `Paper.app/` with `Contents/MacOS/x`, or
  - `Slides.pdf\u202Eppa.` (a bidi-spoofed name).
  
  The user double-clicks it in Finder. Fernwerk maps mode bits into `fileSystemFlags` (`.userExecutable`), so the materialised file is executable locally. Gatekeeper only assesses files that carry `com.apple.quarantine`. If Fernwerk does not set that attribute, a `.command` file runs in Terminal and an unsigned `.app` launches with no prompt. The gain is code execution as the professor on the Mac, then A1 (agent, keychain prompts) and A4.
- **Why the plan does not prevent it:** it calls the mode-derived flags "display only". They are not: they become the local POSIX permissions of the materialised replica. Quarantine is never mentioned. "Remote names are untrusted" covers only `/`, NUL, `.` and `..`.
- **Design change:**
  1. Return `com.apple.quarantine` (agent name Fernwerk, with a timestamp) in `extendedAttributes` for every file and folder item, and verify in M3 that the materialised file carries it (`xattr -p com.apple.quarantine`). Opening a `.command` or `.app` from the mount must produce the Gatekeeper dialog. Make this an M3 acceptance criterion. If the system strips it, stop and re-decide.
  2. Never set `.userExecutable` locally. Expose remote exec bits only as metadata, for example in status or doctor output. This affects nobody, because the stated use is logs, documents and large copies.
  3. Consider refusing to enumerate directories whose names end in package extensions (`.app`, `.bundle`, `.pkg`, `.mpkg`, `.prefPane`, `.kext`, `.plugin`, `.osax`) as packages. Alternatively, at least mark them, given quarantine.
- **Confidence:** high that the exec-bit mapping makes files executable. Medium on default quarantine behaviour. **Not verified:** I found no authoritative Apple statement. One forum report says files written to an extension's temp folder *did* carry quarantine ([thread 701687](https://developer.apple.com/forums/thread/701687)), but that may come from how that developer downloaded the file, not from the system. Treat it as unknown until the M3 test runs.

### H1 (High). Server-side symlinks *are* followed: TOCTOU against the user's uid on a shared server
- **Section:** 1 ("Symlinks: not followed, never traversed"), 6.4, 7 (lexical confinement), 8.6 deleteItem (recursive), 10.
- **Fact:** SFTP v3 has no `O_NOFOLLOW`/`openat`. OpenSSH `sftp-server` resolves every path in OPEN, OPENDIR, STAT, SETSTAT, REMOVE, RMDIR, MKDIR and RENAME through the kernel. **Every intermediate symlink component is followed.** Only LSTAT, READLINK and the final component of REMOVE and RENAME are not. Lexical normalisation in the daemon cannot see this.
- **Attack (T2):** the shared server has a project directory `/proj/x` that is group-writable without the sticky bit, or the attacker owns `/proj/x/sub`. The professor deletes folder `sub` in Finder. Fernwerk recurses: it LISTs `sub/` and then REMOVEs `sub/a`, `sub/b`, and so on. Between the listing and the removes, the attacker renames `sub` away and creates a symlink `sub -> /home/user`. The remaining REMOVE and RMDIR calls run as the professor's uid inside `/home/user`. If the attacker swaps before the listing, `sub/` lists the professor's home and Fernwerk deletes it. This is the classic `rm -rf` race (CVE-2005-3651-style).
  
  Variants:
  - Upload into `sub/new.txt` after the swap writes into the victim's home.
  - The TRUNC fallback in 6.4 opens an existing file with TRUNC. If the file was swapped for a symlink to `~/.bashrc` or `~/.ssh/authorized_keys`, the TRUNC follows it and clobbers the target.
  - SETSTAT/FSETSTAT by path changes the mode of the symlink target.
  
  The attacker gains destruction or modification of the victim's own server files (A6), done by the victim's own uid.
- **Why the plan does not prevent it:** it asserts that symlinks are not followed and confines paths lexically, which is only true for the final component of a few operations.
- **Design change:**
  1. Write the real property into the plan: "paths are resolved by the server and intermediate symlinks are followed; Fernwerk minimises the window but cannot close it over SFTP v3".
  2. **Recursive delete:** walk depth-first using handle-based listing. Before descending into each directory, LSTAT it and require type directory. REMOVE files and symlinks by their own name, because REMOVE does not follow the final component. Abort the whole operation if any LSTAT shows a type change against the listing. Better still, do not implement client-side recursion at all (see M1).
  3. Drop the in-place TRUNC fallback (also L5).
  4. Create temp files with `CREAT|EXCL` (`SSH_FXF_EXCL`). sftp-server maps this to `O_EXCL`, which refuses to follow a pre-planted symlink. After OPEN, use FSTAT on the handle, never STAT on the path, to check type and identity. Use FSETSTAT only, never SETSTAT by path.
  5. At mount time, REALPATH the root once and pin it. On each reconnect, check that REALPATH(root) has not changed; if it has, refuse the mount with an error.
  6. Document in SECURITY.md that mounting directories other users can write to is weaker.
- **Confidence:** high (standard POSIX semantics; sftp-server is a thin syscall wrapper). Not tested here.

### H2 (High). Materialised symlinks point at *local* paths chosen by the server
- **Section:** 8.2 ("symlinkTargetPath from READLINK").
- **Attack (T1/T2):** the attacker creates `notes.txt -> /Users/alice/.zshrc`, `config -> ../../../../../Library/LaunchAgents`, or `id -> /Users/alice/.ssh/id_ed25519`. The replicated File Provider materialises a real local symlink with that target text. The target means nothing on the server's side but resolves on the Mac.
  - The user opens `notes.txt` in an editor and saves. Many editors write through the link, overwriting `~/.zshrc` with content the attacker can partly influence. Combined with a template the attacker provides ("please fill in and save"), this gives persistence.
  - `Archive.zip -> /Users/alice/Documents/secret.pdf`: the user "copies the shared folder to a USB stick", or attaches the file to a mail, and leaks local files. Server-relative relative links (`../x`) also escape the domain root.
  
  The attacker gains local file overwrite or disclosure (A4, A3).
- **Why the plan does not prevent it:** it treats symlinks only as a server-side traversal question. It never considers what the target resolves to locally.
- **Design change:** expose a symlink as a local symlink **only** if its target is relative, contains no `..` that leaves the mount root after lexical resolution against its own directory, and is non-empty. Show every other symlink as a non-followable item: a zero-length read-only regular file named as-is, with the target in metadata, or omit it and log it. Never expose absolute targets.
- **Confidence:** medium-high that the system creates a real symlink from `symlinkTargetPath` (that is the documented purpose of the property). Not tested on macOS 27.

### H3 (High). XPC trust = "same Team ID": siblings, dev builds and all methods are trusted alike
- **Section:** 7 (peer validation), 3.1, 10.
- **Attack (T5):** hexwerk is exploited by a hostile binary file, or a malicious user script runs in it. An unsandboxed hexwerk can look up any Mach service in the user's launchd domain. It connects to `TEAMID.<prefix>.fernwerk.xpc`, passes the "same Team ID, Apple-anchored" requirement, and gets `list/download/upload/remove/rename` on every mount. That covers university data and admin home-lab file systems, often over an already authenticated ControlMaster (H4), so no Touch ID prompt appears.
  
  Two variants:
  - **Dev builds:** any Apple Development-signed build of any of the three apps on the machine carries `get-task-allow`. Same-uid malware (T6) can attach to it with the debugger interface, inject code, and borrow its Team identity.
  - **Squatting:** a user LaunchAgent can claim the Mach service name before fernwerkd. The extension's check of the daemon only helps if that requirement is strict.
- **Why the plan does not prevent it:** the requirement is Team-wide. It does not distinguish Developer ID from Development certificates. Every authorised client gets the full API.
- **Design change:**
  1. Use one requirement per role, with pinned identifiers and the Developer ID anchor in release builds. For example, the daemon accepts the extension, the app and the CLI:
     `anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "TEAMID" and (identifier "<prefix>.fernwerk.provider" or identifier "<prefix>.fernwerk" or identifier "<prefix>.fernwerk.cli")`.
     Clients check the daemon in the same way, with exactly the daemon's identifier.
  2. Debug builds use a separate requirement that is never compiled into release builds.
  3. **Per-role method authorisation:** separate protocols or listener-side checks. Only the extension may call file operations (list/stat/download/upload/mkdir/rename/remove). The CLI and app get status/reload/refresh/doctor/cancel only. The extension does not need reload.
  4. Bind each extension connection to its domain if feasible: an extension instance for domain A may not act on mount B.
  5. Use the app group only for Fernwerk. Never share an app group or keychain group with lesewerk/hexwerk, and say so in docs/decisions.md.
- **Confidence:** high on the trust gap. `setCodeSigningRequirement` (macOS 13+) evaluates the peer's audit token, which avoids PID-reuse races. That is from Apple documentation and my knowledge; I did not re-check it in this session.

### H4 (High). ControlMaster plus ControlPersist turns one Touch ID into a long-lived, uid-wide bearer channel, including to admin hosts
- **Section:** 6.1 (ControlMaster=auto, ControlPersist=600), 6.3.
- **Attack (T6):** OpenSSH's mux master authorises clients only by `getpeereid() == own uid`. Any same-uid process, signed or not, can run `ssh -S ~/Library/Caches/fernwerk/cm/<hash> -O forward ...` or simply `ssh -o ControlPath=... host` and get a new session (a shell) on that server with **no authentication and no Touch ID**. The master lives as long as any SFTP session is active, plus 600 s afterwards. It is a forked background ssh, so it survives fernwerkd quitting or crashing, and survives a mount being removed. The socket path is fixed and predictable.
  
  The user's own reason for Secure Enclave keys is per-use confirmation. Fernwerk silently removes that for every mounted host, and the plan expects to mount admin servers in the home lab. It is also strictly worse than the user's terminal ssh: those connections end when the window closes.
- **Why the plan does not prevent it:** the plan presents multiplexing as a usability win ("one Touch ID prompt per server") and does not mention the bearer-socket property.
- **Design change (pick one; I recommend option a):**
  - **(a) No ControlMaster.** Use one ssh process per mount and multiplex at SFTP level: SFTP already pipelines requests by ID. Give the session a scheduler with a reserved request budget for metadata, so a multi-GB transfer cannot starve listings: for example, at most N of 64 outstanding requests may be transfer READ/WRITE calls, and metadata jumps the queue. This also removes 6.3's extra processes. If parallel throughput really needs a second connection, accept a second Touch ID.
  - **(b) Keep the master but shrink it:** `ControlPersist=no`, so the master dies with its first client, which fernwerkd owns. Put the socket in a per-launch random 0700 directory. Run `ssh -O exit` on mount removal, quit and sleep. Document the residual risk that the socket is open while mounted.
  
  Either way, add `-o ControlMaster=no -o ControlPath=none` for sessions that must not share, and an `idle disconnect` that really ends the authenticated connection.
- **Confidence:** high (OpenSSH mux design; `ssh(1)` and `ssh_config(5)` ControlMaster: verified on this Mac via `man ssh_config`).

### H5 (High). The plan's ssh-option precedence is backwards, and unsafe user options leak into a silent background daemon
- **Section:** 6.1 ("User options in ~/.ssh/config win where they conflict, except BatchMode"), 1 ("honour ~/.ssh/config").
- **Fact (verified):** `ssh_config(5)` on this Mac says: "obtains configuration data from the following sources in the following order: 1. command-line options 2. user's configuration file … for each configuration directive, the first specified value will be used." **Command-line `-o` wins.** So Fernwerk's own ControlPath/ControlMaster already override the user's settings. More importantly, Fernwerk *can* force safe values, and the plan does not use that ability.
- **Attack (T1/T2 plus the user's ordinary config):** many ~/.ssh/config files contain `Host * ForwardAgent yes`, or ForwardAgent for a jump or file host. They also commonly contain `LocalForward`/`RemoteForward`/`DynamicForward`, `ForwardX11`, `RemoteCommand`, `RequestTTY force` or `PermitLocalCommand`.
  
  fernwerkd connects to the shared university server in the background, triggered by Finder activity, and stays connected for hours. With ForwardAgent, **any root on that multi-user server, or any compromise of it, can use the professor's agent for the life of the connection.** That means logging into every home-lab admin host. Secure Enclave keys with Touch ID raise a prompt, but an unexpected Touch ID prompt that appears while Finder is busy gets approved (see M5). Keys without confirmation give no signal at all.
  
  Port forwards in a background master expose Mac-local services to the server (RemoteForward), or server services to every local process (LocalForward), without the user ever opening a terminal.
- **Why the plan does not prevent it:** it explicitly says user options win. It forces only BatchMode.
- **Design change:** always pass, after `-o BatchMode=yes`:
  `-o ForwardAgent=no -o ForwardX11=no -o ForwardX11Trusted=no -o ClearAllForwardings=yes -o PermitLocalCommand=no -o RemoteCommand=none -o RequestTTY=no -o Tunnel=no -o StrictHostKeyChecking=yes` (see M3), `-T`.
  Fix the 6.1 text accordingly: "Fernwerk's -o options take precedence; Fernwerk pins only security-relevant and functional options; everything else (User, HostName, Port, IdentityFile, IdentityAgent, ProxyJump, ciphers, KnownHostsFile) comes from ~/.ssh/config."
  `fernwerk doctor` should run `ssh -G <alias>` and display the effective user, hostname, proxy and identity agent, and warn about anything Fernwerk overrides.
- **Confidence:** high (precedence verified in man page). The agent-forwarding risk is standard.

### H6 (High). Release and CI pipeline: one stolen Developer ID compromises all three apps' trust
- **Section:** 12.
- **Attack (T7):** the repo is open source. A malicious PR, a compromised third-party Action (unpinned tag), or a misconfigured `pull_request_target` workflow gets the Developer ID `.p12` and the notary API key from Actions secrets. The attacker then signs and notarizes malware as the owner's Team. That malware passes every Team-based XPC check (H3) in Fernwerk, lesewerk and hexwerk, and reaches users through Gatekeeper without warnings.
- **Why the plan does not prevent it:** it says only "document the required secrets" and "never commit signing material". The PR workflow and the tag workflow live in the same repo without stated isolation.
- **Design change:**
  - PR workflows use `pull_request` only (never `pull_request_target`), get no secrets, and run with `permissions: contents: read`.
  - The signing workflow runs only on tags, in a GitHub **environment** with required reviewer approval and a tag-protection rule.
  - Pin every Action by commit SHA.
  - Use a notary API key with the "Developer" role, not Admin.
  - Import the certificate into an ephemeral keychain and delete it afterwards.
  - Alternatively, and simpler for a one-person project, sign and notarize **locally** and let CI only build and test. Publish SHA-256 sums with the release.
  - H3's identifier pinning limits the damage of a leak to the pinned identifiers only if the attacker cannot reuse them, which they can. So the key's protection is what matters.
- **Confidence:** high (generic, well-known).

### M1 (Medium-High). Permanent recursive and stale deletes of content the user never saw
- **Section:** 1 (no trash), 8.6 (deleteItem: recursive, ignore versions, "not found = success").
- **Attack / failure (T2 and plain accidents):** the system asks to delete a folder recursively. Fernwerk deletes everything below it on the server, including children that were never enumerated locally: colleagues' files added since the last listing, or a huge subtree the user only saw as a closed folder.
  
  Other triggers for unexpected deletes:
  - a local tool deleting inside `~/Library/CloudStorage/...` (a cleaner app, `rm -rf` in Terminal, a sync tool);
  - a domain reset or reimport in which the system decides items are gone.
  
  All of these become permanent server-side deletes. Deleting a file that another user replaced since the last listing destroys their newer version. "Last writer wins" was decided for writes, not for deletes.
- **Design change:**
  - Honour `baseVersion` on delete: LSTAT the item and compare against the stored version (mtime+size+type). On mismatch, return the item's current state and do not delete; the system re-syncs.
  - For directories, delete only children that are known in the DB with matching versions. If the remote directory has unknown or changed children, stop and return an error such as `.directoryNotEmpty` (verify that code on macOS 27), so the system re-enumerates.
  - Cap a single recursive delete at a number of items or bytes, beyond which it fails and is logged.
  - Log every delete with item count.
  
  This does not contradict the owner's decisions ("immediate and permanent") but limits deletes to what the user actually saw.
- **Confidence:** high on the design gap; medium on the exact File Provider error code.

### M2 (Medium). Upload temp-file handling leaks data and can copy dangerous mode bits
- **Section:** 6.4.
- **Problems:**
  1. The temp file is created with the server's default mode (umask, often 0644 or 0664 in group dirs) and FSETSTAT comes "first", but after creation. While a multi-GB upload of a 0600 file runs (minutes), the partial content is readable by other users on the shared server. Cancelled or crashed uploads leave `.part` files behind with that mode.
  2. Copying the *target's* permission bits blindly: if the target is owned by another user (T2) with mode `06777` or `0666`, the new file, now owned by the professor, becomes setgid or world-writable. The other user can then modify the professor's file. The kernel clears setuid on write, but world-writable remains.
  3. A predictable name pattern combined with a missing `EXCL` gives a symlink pre-plant (H1).
  4. Listings hide every name matching `.*.fernwerk-????????.part`. An attacker can name files that way to hide them from the user, and the user's own stale `.part` files are never visible or cleaned up.
- **Design change:**
  - OPEN the temp file with `CREAT|EXCL|WRITE` and `attrs.permissions = 0600`; sftp-server applies the permissions at create time.
  - Write, fsync, then FSETSTAT to `(targetMode & 0777)` if the target was owned by the same uid, otherwise to the server default (umask-equivalent) without group/other write. Always strip setuid, setgid and sticky.
  - Hide only `.part` names Fernwerk created itself (track them in the daemon) and delete leftovers on reconnect.
- **Confidence:** high (sftp-server honours permissions in OPEN attrs and passes `mode & 07777` to chmod).

### M3 (Medium). Host-key policy can be weakened by user config for a background process
- **Section:** 4.4, 6.1, 8.8.
- **Attack (T8):** the user has `StrictHostKeyChecking accept-new` (common) or `no` for `Host *` or for lab hosts. The first Fernwerk mount of a new host, or a host whose known_hosts entry was removed, accepts whatever key a network attacker presents (accept-new: TOFU silently in the background). With `no`, even a changed key goes through, with only the password- and agent-forwarding restrictions that ssh applies. Interactive TOFU at least shows the user a fingerprint; a daemon does not. `UpdateHostKeys yes` (OpenSSH default when no other options) is fine.
- **Design change:** force `-o StrictHostKeyChecking=yes` (H5 list). Unknown host means a doctor message: "connect once in Terminal". Keep `KnownHostsFile`/`KnownHostsCommand` from the user's config. Spike S3 already tests that unknown keys fail; make it a regression test.
- **Confidence:** high.

### M4 (Medium). Name spoofing and shadowing controlled by other server users
- **Section:** 8.2 (collisions: "enumerate the first, skip the rest"), 10.
- **Attack (T2):**
  - "First" depends on READDIR order, which the server or the creation order controls. An attacker creates `report.pdf` next to the professor's `Report.pdf`, or an NFC/NFD twin, and may get theirs shown instead. Edits then go to the attacker's file.
  - Bidi overrides (U+202E), zero-width characters, homoglyphs and trailing spaces in names disguise file types (`invoice\u202Efdp.app`). This helps C1.
  - Control characters (ESC, newline) in names reach CLI output and logs (L3).
- **Design change:**
  - On collision, skip *all* colliding names (none shown), show a per-folder warning in status, and log them.
  - Refuse to enumerate names containing C0/C1 controls, bidi override/embedding characters (U+202A–202E, U+2066–2069) or non-UTF-8 bytes, and report them as skipped.
  - Use deterministic ordering (byte-sorted) for anything that remains order-dependent.
- **Confidence:** high.

### M5 (Medium). Background-triggered authentication trains the user to approve Touch ID prompts; config auto-reload connects silently
- **Section:** 8.4 (re-list on enumerator interest), 5 (DispatchSource auto-reload), 4.4.
- **Attack (T6):** the system creates enumerators and materialises items for reasons other than user intent: Spotlight, Quick Look, an app's open panel, `materializedItemsDidChange`, wake from sleep. Each reconnect raises an ssh-agent Touch ID prompt that names only "ssh". The user learns to approve ssh prompts that appear "because of Fernwerk". Malware that uses the agent socket directly (T6) times its signing requests to coincide and gets them approved. Separately, any process that can write `~/.config/fernwerk/config.toml` makes fernwerkd connect to an extra host immediately, with no user action.
- **Design change:**
  - Reconnect after idle or sleep **lazily**, only on an operation that needs the network.
  - Show a menu-bar indicator while authenticating ("Fernwerk connecting to example-host…") so the prompt has visible context.
  - New mounts added by a config change become active only after `fernwerk reload` or a menu confirmation, not by file watch alone. Changes to existing mounts can still auto-reload.
  - Document that agents which say what is being signed (or per-key confirmation) are recommended.
- **Confidence:** medium (depends on agent UI and macOS enumeration behaviour).

### L1 (Low). `ssh_path` and `ssh_auth_sock` config keys are unrequested code-execution and redirection knobs
- **Section:** 5.
- Whoever writes the config chooses the binary the unsandboxed daemon executes, and the agent socket. The owner did not ask for either key. A same-uid writer could also edit `~/.ssh/config`, so this is not an escalation today. It does, however, widen the attack surface (H3: a compromised client could not write config, but anything that can write files gets execution inside a signed process with whatever TCC and Keychain context fernwerkd accrues).
- **Change:** drop `ssh_path` and always use `/usr/bin/ssh`, as the plan's own text in section 1 says. Keep `ssh_auth_sock` only if S3 showed it is needed (S3 says the launchd socket works). Otherwise drop it and rely on `IdentityAgent`.

### L2 (Low). Host alias validation is too permissive
- **Section:** 5.
- "No leading `-`, no whitespace" still allows `user@host`, `ssh://user@host:2222`, `%`-tokens, and typos that miss every `Host` stanza and connect by DNS with defaults. That last one sends a connection attempt, using the default identities, to a host the user never vetted.
- **Change:**
  - Allow only `[A-Za-z0-9._-]+`, not starting with `-` or `.`.
  - Require that `ssh -G <alias>` yields a `hostname` different from the alias, or that the alias appears literally in a `Host` line. Otherwise reject with a hint.
  - Show the effective `user@hostname:port` in status.

### L3 (Low). Untrusted text shown to the user: server stderr, banners, file names
- **Section:** 8.8 ("show the exact ssh message"), 9.
- The server controls its banner and remote stderr, and other users control file names. Shown verbatim in the CLI, they allow terminal escape injection. In the menu they allow fake instructions ("Host key changed, run: curl … | sh").
- **Change:**
  - Strip control, ANSI and bidi characters before display.
  - Show only stderr lines that come from the local ssh, distinguishable by the `ssh:` prefix and known patterns, as "the exact ssh message". Label anything else as "remote output".
  - "Run doctor" must pass the mount name as an argv element (AppleScript `quoted form of`), not build a shell string.

### L4 (Low). Resource exhaustion by a malicious server
- **Section:** 6.2, 6.4.
- Several values come from the server and are trusted:
  - `limits@openssh.com` values (max-read-length could be 4 GiB, which affects buffer sizing);
  - a download stream that never hits EOF, filling the disk ("no own cache limit");
  - listings of millions of entries, which the plan does cap.
- **Change:**
  - Clamp limits to [4 KiB, 256 KiB].
  - Stop a download at the size from the open-time FSTAT (+0) and treat extra data as an error.
  - Set an explicit maximum packet size (e.g. 256 KiB + header) and a maximum entries-per-folder value, and put both numbers in the plan.

### L5 (Low). In-place TRUNC fallback breaks atomicity and follows symlinks
- **Section:** 6.4.
- Besides H1, an interrupted upload or a lost network truncates the user's file, which contradicts the M4 acceptance criterion "interrupted upload leaves no partial target".
- **Change:** drop the fallback and fail with a clear permission error. A directory that is not writable while the file is writable is rare.

### L6 (Low). Download consistency checks are path-based and too coarse
- **Section:** 6.4.
- LSTAT by path before and after is racy (H1), SFTP v3 mtime has a granularity of 1 s, and a path can be swapped to a FIFO or device (sftp-server would block on a FIFO: a hang).
- **Change:** after OPEN, FSTAT the handle and require a regular file. Use size and mtime from FSTAT before and after. Set a per-request timeout.

### L7 (Low). Local copies of university data
- **Section:** 1 (local copies left to macOS), 5 (mount removal).
- Materialised files live in `~/Library/CloudStorage`, in Time Machine and Spotlight. Removing a mount with the wrong removal mode loses unsynced uploads; with the other mode it leaves data behind.
- **Change:**
  - Use `remove(domain, mode: .preserveDirtyUserData)`, then report and clean up.
  - In SECURITY.md, require FileVault and note that Time Machine may contain server data. This matters for data-protection rules at the university.

### L8 (Low). Small implementation rules worth stating in the plan
- SQLite access only through prepared statements with bound parameters. Remote names are attacker-controlled.
- Path API: *reject* (do not "normalise") any client path with empty, `.` or `..` components, NUL, or a leading `/`. Normalisation gives ambiguous results.
- Log redaction: also mark host aliases and mount names `%{private}` in mutating-call logs, or accept that they are public and say so.

---

## 3. Checked and fine

- **Sandboxed extension with no network, all SSH in an unsandboxed agent:** the boundary is correct. The extension cannot reach `~/.ssh` or the agent socket.
- **FileHandles instead of local paths over XPC:** prevents the daemon from being a confused deputy for local file access. Good.
- **ssh via argv array, no shell, `--` before the alias:** correct. `ssh -s -- alias sftp` parses as intended.
- **BatchMode=yes forced:** correct; prevents password and passphrase prompts and hangs.
- **Fernwerk never accepts or replaces host keys, stores no secrets, sends no credentials over XPC:** good. Keep it.
- **Mach service name as a child of the app group:** correct for sandboxed lookup. Combined with client-side verification of the daemon, it defends against squatting (after the H3 tightening).
- **`setCodeSigningRequirement` (macOS 13+) on both sides:** right primitive (audit-token based). Only the requirement string is too broad (H3).
- **Hardened runtime, no `disable-library-validation`, no `get-task-allow` in release:** good. Add an M7 check with `codesign -d --entitlements -` for every binary in the DMG.
- **Strict packet-length checks and capping lengths from the server:** good; give concrete numbers (L4).
- **Typed error mapping; auth and host-key errors made visible:** good.
- **Test confinement (`fernwerk-test-<uuid>` only, only the test host):** good. The local `/usr/libexec/sftp-server` (present on this Mac) gives safe CI coverage.
- **SFTP v3 only:** no exposure to server-side extensions beyond the four named ones.
- **Config errors keep the last good config and never remove domains:** good for availability.
- **ProxyJump honoured:** fine. ProxyCommand and `Match exec` run as the user's own config; that is the same trust as the terminal.

## Sources
- `man ssh_config` (OpenSSH on this Mac): option precedence (command line first, first value wins); ControlMaster, ForwardAgent, ClearAllForwardings, PermitLocalCommand, RemoteCommand.
- `man ssh`: `-s`, `-S`, `-O`.
- `man sftp-server`: present at `/usr/libexec/sftp-server`.
- Apple Developer Forums, File Provider extension and quarantine flag: https://developer.apple.com/forums/thread/701687 (anecdotal, not authoritative).
- Apple Developer Forums, quarantine attribute semantics (Quinn): https://developer.apple.com/forums/thread/851710
- Apple, Synchronizing the File Provider extension: https://developer.apple.com/documentation/fileprovider/synchronizing-the-file-provider-extension
