# Task clone dispatcher kit

Before starting a builder, verifier or stage, the engine calls
`~/Library/Application Support/Cherry Flow/bin/cherry-flow clone create` for
the card ID and the repo from its `Repo:` line. The engine passes up to five
distinct additional repos mentioned in `## Context` and `## Scope` as
`--read owner/repo`, in the order they appear. The CLI creates read-only
clones for those repos. The engine saves the result on `s.clone` and gives the
prompt `clone_path` and, when available, the CLI's `read` map as JSON in
`read_paths`.

If create fails, the engine posts the CLI issues once per streak and retries
on subsequent ticks. After three consecutive failures, the Board shows the
card in Needs you with the cause and any command supplied by the CLI. A
successful clone clears the failure and the card returns to its regular flow.
The dispatcher keeps a separate log in `clone-failures.jsonl`. Each row
records a distinct failure for a card and repo, its total count, and the time
it most recently occurred.

The T3 project ID in `t3Project` must point to the empty workspace at
`~/Library/Application Support/Cherry Flow/workspaces/<project>`. The engine
starts threads with `worktree: null`. Set up that T3 project as part of the dispatcher rollout.

The engine calls `clone remove --card` after a builder result, verifier verdict
or stage result, even with an open PR. The CLI keeps clones with unsent work.
The engine posts the CLI's retention note once for that round. A correction
calls create again before the builder receives work. The existing cleanup for
old worktrees runs after Done and PR merge under its original protections.

Removal has a time limit, because the dispatcher waits for it and no other
card moves meanwhile. The CLI gives each git command 60 seconds and keeps the
clone when one runs out. The engine stops a removal after 5 minutes. Both
cases are tried again on the next tick. Set `cloneRemoveTimeoutMs` in
`config.json` to change the engine's limit.

Once an hour the engine calls `clone sweep` for the task clones no round will
remove: a card moved to Done or Discarded by hand, a PR merged or closed during
its review, or a clone kept earlier for work that has been sent since. It passes
`--keep` for every card still in progress, and for a day for a card that ended
with its clone in place, because an agent may still be at work there. The CLI
starts no new removal after 2 minutes, and the engine stops a sweep after 5. A
failed sweep is written to `events.jsonl` and stops no card.

A clone with unsent work always stays. Commits found in a pull request on GitHub
count as sent, also after its branch is deleted. A kept clone loses only the
build folders Git ignores, such as `.build` and `node_modules`.

The prompts tell agents to put extra copies of the repo and builds in
`.cherry-scratch/` inside the clone, not in `/tmp`, where nothing deletes them.
`clone create` adds that folder to `.git/info/exclude`, so it never counts as
unsent work and goes with the clone, or alone when the clone is kept.

A reviewer often copies the repo into its clone to compare or build it. Such a
copy (a worktree, a clone or only the files) is no work when all it holds is in
commits already sent. A changed copy keeps the clone, and its build folders go.

A builder sometimes ends with `RESULT: BLOCKED dependency: <PR> merged` about
the pull request it just opened. Nothing merges that PR before a review, so the
engine takes it as finished and starts the review. It does this only when the
text names one PR, in the card's repo, whose branch is `dsp/<card>`. Waits for
other PRs, for approvals, and on stage or promote cards are unchanged.

## Removed repositories

Each tick reads `added.removedRepos` in `dispatcher-overrides.json`. When the
card's main repo is listed, the dispatcher skips grooming, launch and further
rounds, including verifier and correction rounds. An existing PR stays open.
The dispatcher writes `skipped: repo removed` to `events.jsonl` once per card
and records the warning in dispatcher state so it survives restarts.

## Automatic installation

`scripts/build-app.sh` bundles the kit. When Cherry Flow opens, it checks the
engine and all five prompts in its dispatcher folder before writing any files.
It saves each original it replaces as `*.before-task-clone`. If a check fails,
Overview shows the reason. Opening the app again after a successful install
leaves the engine, prompts and backups untouched. The kit has a revision
number: an engine with an earlier one is upgraded.
A prompt an earlier kit installed is replaced too, when `install-prompts.mjs`
lists its SHA-256 in `previousKitHashes`; its `*.before-task-clone` backup keeps
the original. A change to a prompt adds the hash of the version it replaces.

The builder, verifier and stage use the engine's `clone_path` for repository
work. They treat `read_paths` as read-only and leave clone cleanup to the engine.
The builder establishes the working directory before the existing-PR
instructions because D6 renders that nested prompt without clone variables.

## Failures that are not the PR's

The verifier can run in a session that blocks local sockets, the Keychain and
app windows. A full test run then fails on tests the PR never touched. Both
verifier prompts say when such a failure is not a finding: the output shows the
blocked access or the test fails the same way on the base, and the PR reports
that command's result on the reviewed commit. A missing report is still a
finding. The builder prompt asks for that report.

## Check and apply by hand

The app handles installation. To check an installation or run the kit from the
repo root:

```sh
dispatcher="$HOME/Library/Application Support/Cherry Flow/dispatcher"
engine="$dispatcher/lib/engine.mjs"
prompts="$dispatcher/prompts"
node kits/task-clone/patch-engine.mjs check "$engine" &&
  node kits/task-clone/install-prompts.mjs check "$prompts" &&
  node kits/task-clone/patch-engine.mjs apply "$engine" &&
  node kits/task-clone/install-prompts.mjs apply "$prompts"
```

The engine check validates the patch anchors. The prompts check accepts the
five original prompts by their SHA-256 hashes and the exact replacements
shipped with the kit.

## Restore from backup

Quit Cherry Flow and use an app build from before automatic installation if
you want the restored dispatcher to stay in place. If another kit changed the
engine after task-clone, restore that kit's backup first. Reconcile any edits
made to the prompts after installation before restoring the originals.

```sh
dispatcher="$HOME/Library/Application Support/Cherry Flow/dispatcher"
engine="$dispatcher/lib/engine.mjs"
prompts="$dispatcher/prompts"
test -f "$engine.before-task-clone" || exit 1
for name in builder existingPr verifier verifierRecheck stage; do
  test -f "$prompts/$name.md.before-task-clone" || exit 1
done
cp -p "$engine.before-task-clone" "$engine" || exit 1
for name in builder existingPr verifier verifierRecheck stage; do
  cp -p "$prompts/$name.md.before-task-clone" "$prompts/$name.md" || exit 1
done
```

Keep the backups so a later apply can reuse them.
