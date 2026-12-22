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

## Dispatcher prompts

Install the prompts during the dispatcher rollout after patching the engine.
The builder, verifier and stage use the engine's `clone_path` for repository
work. They treat `read_paths` as read-only and leave clone cleanup to the
engine. The builder establishes the working directory before the existing-PR
instructions because D6 renders that nested prompt without clone variables.

From the repo root, run the check before applying:

```sh
prompts="$HOME/Library/Application Support/Cherry Flow/dispatcher/prompts"
node --test kits/task-clone/prompts.test.mjs
node kits/task-clone/install-prompts.mjs check "$prompts"
node kits/task-clone/install-prompts.mjs apply "$prompts"
```

Check accepts the five original prompts by their SHA-256 hashes and the exact
replacements shipped with the kit. It makes no writes. Apply validates the
whole set, saves each original once as `<name>.md.before-task-clone` and replaces
the prompts. A second apply leaves the prompts and backups untouched.

To restore the five originals after an apply, run the check above first for a
fully installed set. If a prompt has been edited since installation, reconcile
that edit before restoring. Keep the backups so a later apply can reuse them.

```sh
for name in builder existingPr verifier verifierRecheck stage; do
  test -f "$prompts/$name.md.before-task-clone" || exit 1
done
for name in builder existingPr verifier verifierRecheck stage; do
  cp -p "$prompts/$name.md.before-task-clone" "$prompts/$name.md" || exit 1
done
```
