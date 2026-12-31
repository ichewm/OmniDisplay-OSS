# Contributing to OmniDisplay

Bug reports and suggestions are welcome in English or Chinese. Check [troubleshooting](docs/06-quickstart.md#troubleshooting) or [中文排障](docs/quickstart-zh.md) first. For security issues, follow [private reporting guidance](SECURITY.md#reporting).

## Reproduce a problem

Include the revision on both devices, the hardware models, OS versions, connection type, steps, expected behavior and actual result. Say whether the issue survives a reconnect. A short redacted error is usually enough. Leave out raw logs, screen content, addresses, certificates, identifiers and account details.

## Make a focused change

1. Start with [the setup guide](docs/06-quickstart.md) and [source map](docs/architecture.md). Keep credentials and signing in ignored local overrides.
2. Change the XcodeGen specs when adding sources. Run `bash tools/setup.sh` to regenerate. Keep the two ODP files identical.
3. Add a regression to [the default suite](tests/run-tests.sh) for a bug fix. Use deterministic input and isolated preferences. Reserve display creation and global event posting for explicit manual checks.
4. Stage only the intended paths. Check the diff and run the clean source check. Describe your test coverage and any untested hardware in the pull request.

## Test on macOS

Use full Xcode, XcodeGen and Python 3. Optional hardware checks are deliberately separate from automated builds.

| Command | Scope |
| --- | --- |
| `bash tests/run-tests.sh` | Working tree. CLI and menu builds, pairing, transport, synthetic video and input tests. No service shutdown. |
| `bash tests/run-tests.sh --ui` | Also opens a temporary panel and settings window, then exits. Requires a graphical login. |
| `bash tests/check-source.sh --validate-only` | Checks the staged snapshot for unsafe files, unexpected media and broken relative links. |
| `bash tests/check-source.sh` | Generates projects in a temporary copy, runs default tests and checks both unsigned Release bundles against [Version.xcconfig](Config/Version.xcconfig). |
| `bash tests/run-tests.sh --integration` | Includes UI and loopback tests with a real virtual display. Requires macOS 15+, Screen Recording permission for the terminal and an idle service. Quit OmniDisplay first. Windows may move. |

In a Git checkout, `check-source.sh` uses the **index**. Unstaged edits and untracked files are excluded. In an extracted archive it reads the directory and skips generated projects and local signing files. The [CI workflow](.github/workflows/check.yml) runs the clean check without device credentials.

The two preview assets contain sample data. If replacing them, review every frame and inspect metadata before updating the SHA-256 values in [check-source.sh](tests/check-source.sh). Keep real desktop and pairing details out of screenshots.

## Device checks for transport or input changes

Start with the same revision on both ends. Pair over a trusted LAN. Verify one-finger click and drag, two-finger scroll and right-click. Unplug USB, wait for the picture and repeat on Wi-Fi. Rotate, reconnect the cable and verify that releasing a drag releases the pointer. Try Stop Service, restart, then Quit during an active stream. Check that the extra display disappears.

## Prepare release assets

1. Update both values in [Version.xcconfig](Config/Version.xcconfig) and review the [release notes](docs/release.md), changelog and site version. Inspect both app icons before changing any pinned checksums.
2. On a Mac, run `python3 tools/package.py ../OmniDisplay-dist` with a new output directory. Use `--target ios` or `--target mac` for one platform. It builds from the working tree, ignores local signing files, verifies the unpacked bundles and creates a checksum list. Keep provisioning profiles and signed test copies outside the repository.
3. Test the exact ZIP and IPA using [the package guide](docs/packages.md). Repeat if rebuilding. Record the tested hardware, permission prompts, pairing, frame delivery and clean quit.
4. The [package workflow](.github/workflows/package.yml) tests the checkout and adds a source ZIP and release notes to the workflow artifact. A version tag or manual run builds artifacts only by default. Inspect those files before distribution. Never include development certificates or profiles.
5. For an approved existing tag, run the workflow on that tag with `draft_release` enabled. The draft job has no checkout and requires a matching tag. It creates a new draft, leaving published releases untouched. Verify the actual draft attachments before publishing manually.
