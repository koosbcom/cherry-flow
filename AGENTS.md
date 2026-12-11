# AGENTS.md

Cherry Flow is a macOS app plus command-line tools that show and drive an agent workflow (cards, dispatcher, T3 threads). It is one SwiftPM package with no outside dependencies. `Package.swift` lists the targets.

## Commands

Run these from the repo root. Times were measured on an Apple Silicon Mac on a warm `.build`.

| Step | Command | Notes |
|---|---|---|
| Install | `swift package resolve` | No package dependencies, so it only checks the manifest. Needs Swift 6.2+ (tools version) and macOS 26 for the app target |
| Build | `swift build` | About 15 s. Builds every target, the SwiftUI app `CherryFlow` included |
| Test | `swift test` | About 30 s, 619 tests in 77 suites. Run the whole suite before you push |
| One suite | `swift test --filter StuckTests` | Use while you work on one area |
| Lint | `scripts/check-private.sh` | The only lint gate: it fails if a tracked file contains a word from `.private-words`. Run it before every commit and push. No Swift style linter is configured |
| App bundle | `scripts/build-app.sh` | Release build, signed ad hoc, installed into `~/Applications`. Only when a card asks for the app; `swift build` is enough to prove a change compiles |

## Layout

- `Sources/CherryCore/`: all logic, written without UI so it builds and tests on Linux too: parsing, decisions, the vault, the T3 and Trello readers. New behaviour goes here first, in a file named after the feature (`Sources/CherryCore/ReviewLoop.swift`).
- `Sources/CherryStore/`: the SQLite cards database, CherryAgent's socket routes and the MCP server (`Store.swift`, `Agent.swift`, `MCP.swift`).
- `Sources/CherryFlow/`: the SwiftUI app, macOS only (`#if os(macOS)` in `Package.swift`), Swift 5 language mode. Views call into CherryCore and stay thin. Big additions to `AppModel` go in extension files named `AppModel+<Area><step>.swift`, such as `Sources/CherryFlow/AppModel+AddProject10.swift`.
- `Sources/cherry-agent/`, `Sources/cherry-flow/`, `Sources/cherry-inspect/`: one `main.swift` each. `cherry-flow mcp` serves MCP on stdio, `cherry-agent` owns the database, `cherry-inspect` reads a dispatcher folder and changes nothing.
- `Sources/CSQLite/`: system library shim for SQLite on Linux. Leave it alone.
- `Tests/CherryCoreTests/`, `Tests/CherryStoreTests/`: one test file per source area, named `<Area>Tests.swift`.

## Conventions

- **Swift Testing, not XCTest.** `@Suite struct …Tests` with `@Test("T16 silence over 30 minutes") func silence()`; the display name starts with the spec's test id. See `Tests/CherryCoreTests/StuckTests.swift`.
- **Invented, fixed data.** Tests use the helpers in `Tests/CherryCoreTests/Support.swift` (`noon`, `ago(_:)`, `card(_:)`), never the real clock or real cards. Every sample is invented: client names and real card ids belong only in `.private-words`.
- **Fake the shell.** Code that runs `git` or `gh` takes a `CommandRunner` (`ProcessRunner` in `Sources/CherryCore/VaultGit.swift`); tests pass a `FakeRunner` (`Tests/CherryCoreTests/ProjectSetupTests.swift`). Tests that need real git make a temporary repo under `FileManager.default.temporaryDirectory` (`Tests/CherryCoreTests/VaultRelocateAttackTests.swift`).
- **Red first.** A feature lands as a `test: … (step N, red)` commit, then `feat:` or `fix:` commits that turn it green. Commit subjects are `feat|fix|test: <what changed, in plain words> (step N)`; see `git log`.
- **Plain comments.** One-line comments that say why, in plain English (`Package.swift`, `scripts/build-app.sh`).

## Pitfalls

- **New worktrees have no `.private-words`.** The file is gitignored, so `scripts/check-private.sh` exits 2 in a fresh worktree. Copy it from the main clone (`cp ../cherry-flow/.private-words .`) without printing it. Never commit it, edit it or show its words.
- **One SwiftPM at a time per `.build`.** A second `swift build` or `swift test` in the same folder waits with "Another instance of SwiftPM is already running". Wait for it; don't delete `.build/*.lock`.
- **"Executed 0 tests" is normal.** `swift test` prints an empty XCTest summary after the Swift Testing run. Read the line `Test run with N tests in M suites passed`.
- **Slow suites.** `VaultRelocateAttackTests` takes about 19 s (real git repos and file copies); `ProjectDetectTests` and `VaultRelocateTests` about 5 s each. None was flaky in two full runs.
- **SwiftUI only compiles on the Mac.** On Linux, `swift build` skips `CherryFlow`, so a change to `Sources/CherryFlow/` is only proven by a build on macOS.
- **Generated files.** `Assets/AppIcon.png` and `Assets/AppIcon.icns` come from `Assets/AppIcon-source.png` through `scripts/make-icon.py` (needs Pillow). Regenerate them; don't edit them by hand. `.build/` and `.swiftpm/` are build output.
- **Untracked folders that stay untracked.** `vault/`, `docs/`, `specs/` and `HANDOFF.md` name clients and are kept out of git. Some source comments point at `specs/…` files you won't find in a clone. Stage files by name rather than `git add -A`, so tool output such as `graphify-out/` stays out of commits.
- **No network in tests.** The suite needs no network or account. The app and tools reach T3, Trello, GitHub (`gh`) and `~/Library/Application Support/Cherry Flow/` only when run, so leave `scripts/build-app.sh --open` and `cherry-agent` to cards that ask for them: they act on live data.
- **No CI.** There are no CI workflows, so the commands above, run locally, are the only check before review.
