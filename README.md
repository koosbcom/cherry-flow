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

## CLI

Use the installed CLI's absolute path from dispatcher scripts and agent commands.

```sh
cli="$HOME/Library/Application Support/Cherry Flow/bin/cherry-flow"
"$cli" clone create --card CARD-42 --repo example/app --read example/docs
"$cli" clone remove --card CARD-42
"$cli" clone sweep --keep CARD-43
```

Clones live in `~/Library/Application Support/Cherry Flow/clones/`. Each command
writes one JSON line to stdout. Argument errors write usage to stderr and exit 2.

- `create` checks Git and GitHub access before cloning. Its response includes
  `status` (`created`, `reused`, or `failed`), the write clone `path` or null,
  a `read` map of repository names to available paths, and an `issues` list.
  Exit 0 means the write clone is available. Read clone failures appear in
  `issues`.
- `remove` checks both write and read clones for the card and deletes those
  whose work is safely on GitHub. The response includes per-folder `results`
  and a `note` when a clone was kept because of unsent work.
- `sweep` checks task and read clones with the same cleanup rules and response.
  Repeat `--keep` for each active card. Session clones are left in place.

## Dispatcher setup

Install [dispatcher provider recovery](kits/dispatcher-recovery/README.md) when provisioning or upgrading a standalone dispatcher with provider routing enabled.

The [chat builder model kit](kits/chat-builder-model/README.md) lets the dispatcher apply model changes confirmed in the app.

## Releases

Create and publish a GitHub release through the Releases page or with `gh`:

```sh
gh release create v0.6.0 --target <commit> --generate-notes
```

`<commit>` must be a commit that contains `.github/workflows/release.yml` (such as `main`), because GitHub Actions runs the workflow from the tagged commit. If the app version changed, update `VERSION`, run `scripts/stamp-version.sh`, and commit both before tagging.

Publishing a release triggers `.github/workflows/release.yml` on a macOS arm64 runner (`xcode-27`), which runs `scripts/package-release.sh --commit <tag-sha> --out <dir>` and uploads two assets to the release with `gh release upload --clobber`:

- `CherryFlow-<version>-macos-arm64.zip` (the ad hoc signed `Cherry Flow.app` bundle)
- `CherryFlow-<version>-macos-arm64.zip.sha256` (its SHA-256 checksum; verify a download with `shasum -a 256 -c CherryFlow-<version>-macos-arm64.zip.sha256`)

If `scripts/package-release.sh` fails, the workflow fails and attaches no files to the release.
