# AGENTS.md

Cherry Flow is a macOS app plus command-line tools that show and drive an agent workflow (cards, dispatcher, T3 threads). It is one SwiftPM package with no outside dependencies. `Package.swift` lists the targets.

## Rules

These rules win over a card. If one blocks the work, stop and say so.

- Work only in this repo. Leave other projects' folders and repos untouched.
- Keep secrets out of reach: never read, print or commit `.env` files, keys or tokens.
- Change CI, branch protection, deploy or cloud settings only when the card asks for it.
- Run `scripts/check-private.sh` before every commit and push. Edit the script or its word list only when the card asks for it.
- Leave signing alone: never read or export signing certificates, provisioning profiles or Keychain items, and never change signing or team settings.
- Publish a build (App Store, TestFlight, notarization, release tags) only when the card asks for it.
- Build and test with `swift build` and `swift test`. Add a package dependency only when the card asks for it.
- Before declaring a PR ready, fetch and integrate the latest base branch, resolve any merge conflicts locally preserving both sides' intent, validate locally with lint and tests, push, and confirm GitHub reports `MERGEABLE` on the published head SHA; only ask the user for help when a product decision is needed or you cannot resolve it.

## Pull requests and merge conflicts

Every PR must be conflict-free against its base branch before you declare it ready or hand it to the user.

- **Integrate and resolve locally.** Fetch the latest base branch (`git fetch origin <base>`), integrate it into the PR branch (`git merge origin/<base>`), and resolve any conflicts yourself keeping the intent of both sides. Never discard one side's changes just to make the conflict disappear.
- **No unnecessary force push.** Prefer merging the base branch into the PR branch and pushing normally. Never use `--force` or `--force-with-lease` unless strictly necessary.
- **Validate locally before pushing.** Confirm there are no unresolved conflict markers or unmerged files (`git status`, `git diff --check`), then run the repo's lint (`scripts/lint.sh`), privacy check (`scripts/check-private.sh`), build (`swift build`), and full test suite (`swift test`).
- **Publish and confirm `MERGEABLE` on the published SHA.** Push the updated branch, then confirm with `gh pr view --json mergeable,mergeStateStatus,headRefOid` that `headRefOid` matches the published commit (`git rev-parse HEAD`) and GitHub reports `mergeable == MERGEABLE` (and `mergeStateStatus` is neither `DIRTY` nor `UNKNOWN`; wait and re-check if GitHub is still computing `UNKNOWN`) before declaring the PR ready or handing it to the user.
- **When to ask the user for help.** Only ask the user when the resolution depends on a product decision or you cannot resolve the conflict safely yourself. Your help request must list every conflicting file and explain what each side (the base branch and the PR branch) intended. Never hand a PR to the user in a conflicting state without that explanation.

## Commands

Run these from the repo root. Times were measured on an Apple Silicon Mac on a warm `.build`.

| Step | Command | Notes |
|---|---|---|
| Install | `swift package resolve` | No package dependencies, so it only checks the manifest. Needs Swift 6.2+ (tools version) and macOS 26 for the app target |
| Build | `swift build` | About 15 s. Builds every target, the SwiftUI app `CherryFlow` included |
| Test | `swift test` | About 30 s. Two Swift Testing runs: 168 tests in 28 suites (CherryStoreTests) and 1890 tests in 205 suites (CherryCoreTests). Run the whole suite before you push |
| One suite | `swift test --filter StuckTests` | Use while you work on one area |
| Lint | `scripts/lint.sh` | SwiftLint with `.swiftlint.yml` at the root, strict, so any violation fails. Needs `swiftlint` (`brew install swiftlint`, version 0.65.1 as in CI). CI's `lint` job runs the same script on every pull request; `README.md` names it too |
| Private words | `scripts/check-private.sh` | Fails if a tracked file contains a word from `.private-words`. Run it before every commit and push |
| App bundle | `scripts/build-app.sh` | Release build, signed ad hoc, installed into `~/Applications` (`--dest <dir>` builds elsewhere). Only when a card asks for the app; `swift build` is enough to prove a change compiles |
| CLI | `"$HOME/Library/Application Support/Cherry Flow/bin/cherry-flow"` | `scripts/build-app.sh` puts the CLI in `Cherry Flow.app/Contents/MacOS/cherry-flow`; the app, when it opens, links it at that absolute path. Agents call the CLI by the absolute path, not by PATH. No link is made in `/usr/local/bin` or `~/.local/bin` |

## Layout

- `Sources/CherryCore/`: all logic, written without UI so it builds and tests on Linux too: parsing, decisions, the vault, the T3 and Trello readers. New behaviour goes here first, in a file named after the feature (`Sources/CherryCore/ReviewLoop.swift`).
- `Sources/CherryStore/`: the SQLite cards database, CherryAgent's socket routes and the MCP server (`Store.swift`, `Agent.swift`, `MCP.swift`).
- `Sources/CherryFlow/`: the SwiftUI app, macOS only (`#if os(macOS)` in `Package.swift`), Swift 5 language mode. Views call into CherryCore and stay thin. Big additions to `AppModel` go in extension files named `AppModel+<Area><step>.swift`, such as `Sources/CherryFlow/AppModel+AddProject10.swift`.
- `Sources/cherry-agent/`, `Sources/cherry-flow/`, `Sources/cherry-inspect/`: one `main.swift` each. `cherry-flow mcp` serves MCP on stdio, `cherry-agent` owns the database, `cherry-inspect` reads a dispatcher folder and changes nothing.
- `Sources/CSQLite/`: system library shim for SQLite on Linux. Leave it alone.
- `Tests/CherryCoreTests/`, `Tests/CherryStoreTests/`: one test file per source area, named `<Area>Tests.swift`.

## Conventions

- **Swift Testing, not XCTest.** Every suite is `@Suite struct …Tests` with `@Test` functions. Most tests carry a display name, often starting with the spec's test id: `@Test("T16 silence over 30 minutes")` in `Tests/CherryCoreTests/StuckTests.swift`. Some are unnamed (`@Test func planOrderForANewProject()` in `Tests/CherryCoreTests/ProjectSetupTests.swift`). For a new test tied to a spec, name it with the spec's id.
- **Invented data, fixed clock where time matters.** Most time-based tests use the helpers in `Tests/CherryCoreTests/Support.swift` (`noon`, `ago(_:)`, `card(_:)`); a few call `Date()` where the exact time doesn't change the result (`Tests/CherryCoreTests/FeatureProgressTests.swift`). Use `noon` and `ago(_:)` when the outcome depends on time. Every sample is invented: client names and real card ids belong only in `.private-words`.
- **Fake the shell.** Code that runs `git` or `gh` takes a `CommandRunner` (`ProcessRunner` in `Sources/CherryCore/VaultGit.swift`); tests pass a `FakeRunner` (`Tests/CherryCoreTests/ProjectSetupTests.swift`). Tests that need real git make a temporary repo under `testTemp` (`Tests/CherryCoreTests/VaultRelocateAttackTests.swift`).
- **Temporary folders go in `testTemp`.** It is one folder per test run, deleted when the run ends (`TestTemp.swift` in each test target). Use `shortTestTemp` for a socket path. A folder made straight in `FileManager.default.temporaryDirectory` or `/tmp` stays on the Mac for good.
- **Red first, often.** Many changes land as a `test: … (step N, red)` commit followed by the `feat:` or `fix:` that turns it green, for example `4e9664b` (red) then `f84790a fix: joins (step 10)`. Other changes come as a single `feat:` or `fix:` commit. Most subjects are `feat|fix|test: <what changed, in plain words> (step N)`; merge commits and the odd `docs:` or `chore:` also appear in `git log`.
- **Plain comments.** One-line comments that say why, in plain English (`Package.swift`, `scripts/build-app.sh`).

## Localization

The app ships in English and Brazilian Portuguese (pt-BR). The language follows macOS only: the per-app setting in System Settings › General › Language & Region › Applications, or `-AppleLanguages '(pt-BR)'` at launch. There is no in-app language picker and no UserDefaults language key; don't add one.

- **One catalog per screen.** Text lives in `Sources/CherryFlow/Resources/<Table>.xcstrings` (`en` source, `pt-BR` translated). Shared words (OK, Cancel, Close, Save, Open, None yet) are in `Common.xcstrings`. A new screen adds its own table so parallel cards don't edit one file. Every table carries a `probe` key ("English" / "Português (Brasil)").
- **Always name the bundle.** SwiftUI looks in `Bundle.main`, which has no catalogs. Write `Text("Save", tableName: "Common", bundle: .cherry)` or `String(localized: "…", table: "<Table>", bundle: .cherry)`; `Text(verbatim:)` for text that is not translated. `swift build` makes no type-safe symbols, so keys are the English literals. `Bundle.cherry` is in `Sources/CherryFlow/Localization.swift`; never use `Bundle.module` directly, because it stops the hand-built app.
- **CherryCore text** goes through `coreText("…", table: "<Table>")`; the app installs the hook at launch, and its keys live in the same catalogs.
- **Machine-read text stays English.** Text written to cards, threads, prompts, logs or the dispatcher is listed, one `<string> # <reason>` per line, in `Tests/CherryCoreTests/Fixtures/machine-read/<Table>.txt`.
- **Tests.** `LocalizationCatalogTests` checks every catalog (pt-BR present, state `translated`, same `%lld`/`%@`). A screen card also runs `unlocalizedLiterals(in:)` and `untranslatedSentences(in:allow:)` from that file on its source lines and expects both empty.
- **Probe.** `scripts/build-app.sh --dest "$TMPDIR/cf"` then `"$TMPDIR/cf/Cherry Flow.app/Contents/MacOS/CherryFlow" --l10n-probe -AppleLanguages '(pt-BR)'` prints the language, each table's `probe` value and `coreText`, and exits without opening a window or reading data.

## Credentials Keychain

Project credentials (the secure-credentials feature) use the Security framework (`SecItemAdd`, `SecItemUpdate`, `SecItemDelete`, `SecItemCopyMatching`), not the `enum Keychain` in `Sources/CherryFlow/Services.swift`: that one shells out to `/usr/bin/security` and refuses spaces, quotes, backslashes and non-ASCII.

- **Owner.** The `cherry-flow` CLI (`Cherry Flow.app/Contents/MacOS/cherry-flow`) is the only binary that calls the Keychain. The app saves through it with the value on stdin; `cherry-flow run` reads it directly.
- **Chosen variant: (c), the login keychain.** Generic password items (`kSecClassGenericPassword`) with `kSecAttrService` and `kSecAttrAccount`, default accessibility (no `kSecAttrAccessible`) and no `kSecUseDataProtectionKeychain`. The login keychain accepts `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` on write (`SecItemAdd` returns 0) but does not store it: the item read back has no `kSecAttrAccessible`, so don't rely on it. The spike used the service `Cherry Flow credentials probe`; the real service name is set by later cards.
- **Why not (b), the data protection keychain.** An ad hoc signed binary has no `keychain-access-groups` entitlement, so every write returns `-34018` (`errSecMissingEntitlement`).
- **A rebuild may make reads prompt.** The item's ACL trusts the creating binary, and an ad hoc rebuild changes the cdhash (and with it the signing identifier, `probe-cli-<hash>`). The runs disagree. On 2026-12-15 (macOS 27.0.1), both reads of the value by the rebuilt binary (`SecItemCopyMatching` with `kSecReturnData`) hung on a permission prompt until the 20 s cap. On 2026-12-16, on the same Mac, the rebuilt binary read the value with no prompt, also with cdhashes new to that run (the run id is compiled into both builds). The cause of the difference is not known. In every run, the rebuilt binary's attribute-only lookup (`kSecReturnAttributes`, no data), `SecItemUpdate` and `SecItemDelete` returned 0 without a prompt. Not tested: what happens after someone clicks Allow or Always Allow. Cards that rebuild the app should expect a read to hang and never treat that as a failure of their own code.
- **`swift test` can use it (variant e passed).** A SwiftPM test process writes, reads, updates and deletes with the (c) attributes without a prompt or `-34018`, because the test binary created the item itself. Give each test an account name unique to the run, so parallel runs never touch each other's items, and delete the item at the end of the test.
- **Check.** `scripts/credential-keychain-probe.sh` builds a throwaway `Probe.app` under `$TMPDIR` with `probe-cli` as a helper, signed in the order `scripts/build-app.sh` uses (helper first, then the app), runs every variant with a 20 s cap per call and account names unique to the run, and prints the table; `sobra` must be `-25300`, and a variant whose item is not proven gone counts as `fails` (the folder with the creating binary is then kept for cleanup). The probe deletes its own items and verifies that with `SecItemCopyMatching`, because the `security` CLI cannot see the data protection keychain. It can raise a permission dialog on screen; dismiss it, the probe moves on after 20 s.
- **New worktree.** Nothing to set up: the Keychain is per user, not per checkout, and the probe and tests create their own items. Never copy, export or read other Keychain items into a worktree.
- Any status other than `0` and `-25300` (for example `-25293` `errSecAuthFailed`, seen on some Macs after macOS 26.4) is a real error: report it, don't retry in a loop.

## Pitfalls

- **New worktrees have no `.private-words`.** The file is gitignored, so `scripts/check-private.sh` exits 2 in a fresh worktree. Copy it from the main clone (`cp ../cherry-flow/.private-words .`) without printing it. Never commit it, edit it or show its words.
- **One SwiftPM at a time per `.build`.** A second `swift build` or `swift test` in the same folder waits with "Another instance of SwiftPM is already running". Wait for it, and leave SwiftPM's lock file `.build/.lock` in place.
- **"Executed 0 tests" is normal.** `swift test` first prints empty XCTest summaries, then one Swift Testing summary per test target. Check both lines: `Test run with 46 tests in 8 suites passed` (store) and `Test run with 640 tests in 79 suites passed` (core).
- **Slow suites.** `VaultRelocateAttackTests` takes about 19 s (real git repos and file copies); `ProjectDetectTests` and `VaultRelocateTests` about 5 s each. None was flaky in two full runs.
- **SwiftUI only compiles on the Mac.** On Linux, `swift build` skips `CherryFlow`, so a change to `Sources/CherryFlow/` is only proven by a build on macOS.
- **Generated files.** `Assets/AppIcon.png` and `Assets/AppIcon.icns` come from `Assets/AppIcon-source.png` through `scripts/make-icon.py` (needs Pillow). Regenerate them; don't edit them by hand. `.build/` and `.swiftpm/` are build output.
- **Untracked folders that stay untracked.** `vault/`, `docs/`, `specs/` and `HANDOFF.md` name clients and are kept out of git. Some source comments point at `specs/…` files you won't find in a clone. Stage files by name rather than `git add -A`, so tool output such as `graphify-out/` stays out of commits.
- **No network in tests.** The suite needs no network or account. The app and tools reach T3, GitHub (`gh`) and `~/Library/Application Support/Cherry Flow/` only when run, so leave `scripts/build-app.sh --open` and `cherry-agent` to cards that ask for them: they act on live data.
- **CI.** `.github/workflows/tests.yml` (`swift test` on Linux, on pull requests into `main`) and `.github/workflows/lint.yml` (`lint`, on every pull request) run in CI. Neither builds the SwiftUI app, so a change to `Sources/CherryFlow/` still needs `swift build` on the Mac.
