# Task clone dispatcher kit

Before starting a builder, verifier or stage, the engine calls
`~/Library/Application Support/Cherry Flow/bin/cherry-flow clone create` for
the card ID and the repo from its `Repo:` line. The engine passes up to five
distinct additional repos mentioned in `## Context` and `## Scope` as
`--read owner/repo`, in the order they appear. The CLI creates read-only
clones for those repos. The engine saves the result on `s.clone` and gives the
prompt `clone_path` and, when available, the CLI's `read` map as JSON in
`read_paths`. If create fails, the engine posts the CLI issues and retries on
the next tick.

The T3 project ID in `t3Project` must point to the empty workspace at
`~/Library/Application Support/Cherry Flow/workspaces/<project>`. The engine
starts threads with `worktree: null`. Set up that T3 project and the clone-aware
prompts as part of the dispatcher rollout.

The engine calls `clone remove --card` after a builder result, verifier verdict
or stage result, even with an open PR. The CLI keeps clones with unsent work.
The engine posts the CLI's retention note once for that round. A correction
calls create again before the builder receives work. The existing cleanup for
old worktrees runs after Done and PR merge under its original protections.

## Removed repositories

Each tick reads `added.removedRepos` in `dispatcher-overrides.json`. When the
card's main repo is listed, the dispatcher skips grooming, launch and further
rounds, including verifier and correction rounds. An existing PR stays open.
The dispatcher writes `skipped: repo removed` to `events.jsonl` once per card
and records the warning in dispatcher state so it survives restarts.

## Check and apply

From the repo root, run:

```sh
engine="$HOME/Library/Application Support/Cherry Flow/dispatcher/lib/engine.mjs"
node --test kits/task-clone/test.mjs
node --test kits/task-clone/removed-repos.test.mjs
node kits/task-clone/patch-engine.mjs check "$engine"
node kits/task-clone/patch-engine.mjs apply "$engine"
```

Check reads the engine and validates the patch anchors. Apply validates the
same anchors, saves the original as `engine.mjs.before-task-clone` and replaces
`engine.mjs`. Repeating apply leaves both files as they are.

## Restore

This restores the engine to the version saved before apply. If other kits
changed the engine after this one, restore their backups first.

```sh
cp -p "$engine.before-task-clone" "$engine"
```
