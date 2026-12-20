# Cherry Flow

A macOS app plus command-line tools that show and drive an agent workflow. One SwiftPM package, no outside dependencies; `AGENTS.md` has the full command list and conventions.

## Commands

Run from the repo root.

| Step | Command |
|---|---|
| Build | `swift build` |
| Test | `swift test` |
| Lint | `scripts/lint.sh` (SwiftLint with `.swiftlint.yml`; install with `brew install swiftlint`) |

CI runs `scripts/lint.sh` in the `lint` job on every pull request.
