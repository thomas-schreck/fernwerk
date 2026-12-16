# Conventions

Taken from the sibling projects lesewerk and hexwerk
(`github.com/thomas-schreck/{lesewerk,hexwerk}`, read at lesewerk `504e4e9`
and hexwerk `139b6e1`). Fernwerk follows them unless the plan or
`docs/decisions.md` says otherwise.

## Build system

- **No Xcode project.** Both siblings are a Swift package (`Package.swift`,
  `swift-tools-version: 6.2`) plus a `Makefile` that assembles the app bundle
  by hand (`make app` → `dist/<name>.app`), copies executables into
  `Contents/MacOS` and `Contents/XPCServices`, patches `Info.plist` with
  PlistBuddy and signs inside out. Everything builds with the Command Line
  Tools alone. `*.xcodeproj` is in `.gitignore`.
- `Package.swift` carries the snippet that adds the swift-testing plugin path
  when the Command Line Tools are the active developer directory.
- Tests use swift-testing (`@Test`), one test target `<Name>CoreTests`.
- Make targets: `test`, `build`, `app`, `install-app`, `dist`, `sbom`,
  `coverage`, `format`, `lint`, `clean`, `icon`; hexwerk adds `cli` (install
  to `$(PREFIX)/bin`, `PREFIX ?= ~/.local`).
- Platform in `Package.swift`: `.macOS("26.0")`; `LSMinimumSystemVersion` 26.0.

## Identifiers and signing

- Bundle ID prefix: **`de.schreck-thomas`** (`de.schreck-thomas.hexwerk`,
  `de.schreck-thomas.hexwerk.Parser`, `de.schreck-thomas.hexwerk.cli`).
- Team ID: **`BZ2FAUGS9B`**. It appears only in the release workflow, as
  `SIGN_ID: "Developer ID Application: Thomas Schreck (BZ2FAUGS9B)"`.
- `SIGN_ID ?= -`: local builds are ad-hoc signed, releases pass the Developer
  ID. Always `--options runtime`; Developer ID adds `--timestamp`.
- Notarization: `scripts/notarize.sh PATH` with a notarytool keychain profile
  (`NOTARY_PROFILE`) or an App Store Connect key (`NOTARY_KEY_PATH`,
  `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID`). Staples app and DMG.
- Version: `scripts/version.sh` from the nearest `v*` tag
  (`0.2.0+5.gabc1234`, `+dirty`), fallback `Resources/Info.plist`. The
  release passes `VERSION` from the tag and `BUILD` from the run number.
  The commit goes into `Info.plist` as `<Name>Commit`.

## Configuration

- Directory: `$XDG_CONFIG_HOME/<name>` if set and non-empty, else
  `~/.config/<name>` (`HexwerkPaths.config`). lesewerk has no config.
- Format: **JSON**, file **`settings.json`**, read with Foundation (no
  dependency), written pretty-printed with sorted keys, atomically.
- Error style there: unreadable settings fall back silently. Fernwerk needs
  more (plan section 5) and reports errors, see `docs/decisions.md`.

## CLI

- swift-argument-parser (`from: "1.6.0"`), one `ParsableCommand` per
  subcommand, `version:` from build info, `--json` flags for machine output.
- Errors: `fernwerk: <message>` on stderr, then `throw ExitCode(n)`.
- Installed by `make cli` to `~/.local/bin` (convention of `~/src/Makefile`).
- Help texts ASCII only (generate-manual drops other characters).
- Release ships completions and a man page (`make cli-docs`).

## Code style and lint

- `.swift-format` identical in both siblings (copied here): 4 spaces, line
  length 140. `make format`, `make lint` (`swift format lint --strict`).
- Swift 6 language mode, strict concurrency, warning-free.
- Comments explain why, not what. Every input is hostile: checked arithmetic,
  bounds and depth limits, no unbounded memory or time.
- User-facing texts in the siblings are English literals in `L("…")` with
  German translations and a `LocalizationTests` check.

## Repository and process

- License: **MIT**, "Copyright (c) 2026 Thomas Schreck".
- Files: `README.md`, `LICENSE`, `SECURITY.md`, `CONTRIBUTING.md`,
  `GOVERNANCE.md`, `CODE_OF_CONDUCT.md`, `THIRD_PARTY_NOTICES.md`,
  `.github/{CODEOWNERS,PULL_REQUEST_TEMPLATE.md,dependabot.yml,ISSUE_TEMPLATE/}`.
- Process (GOVERNANCE.md): every change starts with an issue and arrives as a
  pull request, squash-merged by the maintainer; required checks
  `build-test` and `address-sanitizer`.
- Commits: imperative summary ≤ 72 characters, blank line, the why;
  reference the issue. Author `Thomas Schreck <tom@schreck-thomas.de>`.
- README sections (hexwerk): Features, Requirements, Download, Build and
  install, Command line, Where … stores data, Contributing, License.
  lesewerk adds Security and Limitations.

## CI and release

- Workflows: `ci.yml` (build, test, version script), `coverage.yml` (with a
  `lint` job), `sanitizers.yml` (ASan), `codeql.yml`, `fuzz.yml`,
  `scorecard.yml`, `release.yml`; Dependabot weekly for actions and Swift.
- Runner `macos-26`. Actions pinned by commit SHA, `persist-credentials:
  false`, `permissions: contents: read` at the top.
- Release on tag `v*`: tests, signing keychain from secrets
  (`DEVELOPER_ID_P12`, `DEVELOPER_ID_P12_PASSWORD`, `NOTARY_KEY`,
  `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID`), `make dist` (DMG + ZIP +
  `SHA256SUMS`, notarized), SPDX SBOM, build provenance and SBOM
  attestations, `gh release create`; a `-suffix` tag is a pre-release.
- hexwerk also ships Sparkle and a Homebrew tap; both are non-goals for
  Fernwerk v1.
