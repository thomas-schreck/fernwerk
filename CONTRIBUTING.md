# Contributing to Fernwerk

Thanks for helping! Please read [GOVERNANCE.md](GOVERNANCE.md) first. In
short: **every change starts with an issue and arrives as a pull request.**
Fernwerk writes to and deletes on real servers, so please also read
[SECURITY.md](SECURITY.md) and the design in [docs/plan.md](docs/plan.md)
before changing anything that touches them.

## Build and test

Requirements: macOS 27 on Apple silicon with the Swift 6 toolchain
(Command Line Tools are enough, Xcode is not needed).

```sh
swift build          # debug build of the libraries, daemon, worker and CLI
swift test           # the test suite (no network, no server needed)
make test-asan       # the tests under the Address Sanitizer
make provider        # the File Provider extension (SwiftPM cannot build it)
make app SIGN_ID="Developer ID Application: …"
make install-app SIGN_ID="…"   # into ~/Applications, then started
```

Bundles are only ever signed with a Developer ID: File Provider and the app
group need the Team ID, and the XPC code signing requirements trust nothing
weaker (plan 13). Without one, contribute through `swift test` and
`make provider`; CI does the same.

`scripts/xpc-tests.sh "<signing identity>"` checks that the daemon refuses
XPC clients with another identity. The decoders have fuzz tests that run
briefly in `swift test`; for a longer run:
`FERNWERK_FUZZ_SCALE=100 swift test --filter 'FuzzTests|WorkerProtocolTests/fuzz'`.

`make app` takes the version from the nearest release tag
(`scripts/version.sh`): `0.1.0` on the tag itself, `0.1.0+5.gabc1234` five
commits later, `+dirty` with uncommitted changes. `scripts/version-test.sh`
tests the script.

## Testing against a server

Never test against a server or folder that holds data you care about.
Deletes through Fernwerk are permanent. Use a test account or a folder
named for the test (e.g. `fernwerk-test-<uuid>`) and remove it afterwards.

## Coverage and formatting

```sh
make coverage        # swift test --enable-code-coverage + line coverage per module
make lint            # swift-format check (config in .swift-format)
make format          # swift-format in place
```

Coverage runs in CI on every pull request (workflow *Coverage*); it is
informational, there is no threshold.

## Workflow

1. Find or open an issue and say that you are working on it.
2. Fork the repository and create a branch from `main`, named after the
   issue, e.g. `fix/12-rename-loses-tags`.
3. Make focused commits. Commit messages: short imperative summary line
   (≤ 72 characters), blank line, explanation of *why*. Reference the issue.
4. Add or update tests. Bug fixes need a regression test that fails without
   the fix.
5. Run `swift test` and `make lint` locally.
6. Open a pull request using the template. Start the description with
   `Closes #<issue>`.

## Code guidelines

- Swift 6 with strict concurrency; keep the code warning-free.
- Treat the server, every name and every reply as hostile: no traps on
  malformed data, no unbounded memory or time, no path built from a name
  that was not checked (`PathPolicy`, `NamePolicy`).
- Split and measure paths in bytes or Unicode scalars, never in Swift
  characters.
- No new ssh options, entitlements, XPC methods or network access without
  an issue that discusses the risk.
- Code comments explain *why*, not *what*.
- User-facing texts are English source literals wrapped in `L("…")`, with
  the German translation in `Sources/FernwerkCore/Localization/`.
  The localization tests fail for missing or unused translations.

## Licensing

By submitting a contribution you agree that it is licensed under the
project's MIT License. Do not add code or data under incompatible licenses.
New dependencies must be discussed in an issue first and added to
`THIRD_PARTY_NOTICES.md` and `scripts/sbom.py`.
