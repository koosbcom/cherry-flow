# Native agents dispatcher kit

Cherry Flow installs this kit after task-clone when the app opens. Every new
thread starts through `cherry-flow agent`. Commands for a saved thread go to
Cherry Flow for IDs starting with `cf-` and to T3 for all other IDs.

The CLI starts in the task clone if the engine has one. Otherwise it uses
`~/Library/Application Support/Cherry Flow/workspaces/<project>`, where
`<project>` is the Cherry Flow project name, and creates that empty folder when
it is missing. The installed adapter calls the
CLI at `~/Library/Application Support/Cherry Flow/bin/cherry-flow`. If the
dispatcher creates a new clone for a correction, the native thread resumes the
conversation in that clone.

A sole configured review provider can review its own code. With multiple
review providers, the dispatcher excludes providers that worked on the code.
When the eligible providers for a role are out of quota, the dispatcher posts
one `Waiting for quota until <ISO>` comment for the wait. It checks again on
each tick and starts as soon as a provider can work.

## Lost verifier and decider sessions

If CherryAgent answers `agent session not found` for a verifier or decider
session, for example after a power cut before the session was saved, the
dispatcher starts a new session for the same step. The verifier gets the same
launch on the same commit, and the review round does not advance. This
includes the scoped review.

A verifier started before this kit was updated has no saved launch. The dispatcher
takes the commit and round from the card's saved state, and CI, or the scoped
gate for a scoped review, starts one new verifier for them, with the same
recheck rules. If commits were pushed in the meantime, the new
commit gets a normal review instead. The decider gets the same question, which
does not count as a second decision, even after a wait for quota.

A step is one commit and one review round. Each swap is saved as one record
with the step, the commit, the round, the old session ID and the new session ID.
A record counts only for its own commit and round. A new commit drops the
record and gets its own swap. The dispatcher saves the record right before it
starts the new session. If it
restarts at that point, it does not start another session. The card goes to
Needs you with a request to check for an orphan thread. The dispatcher writes
one line to `events.jsonl` when it finds the session missing. It writes another,
with the new session ID, as soon as that session exists. It replaces a session
once per step. If the new session is also lost, the dispatcher stops the card in
Needs you, as it did before. Builder sessions and other agent errors work as
before.

## Decider access and closed format

The decider and the groomer start with full access, like the verifier, so the
commands their prompts ask for (`gh pr diff`, reading the repo) run. A
read-only session gets only the Chat tools, which refuse them. The prompts still
forbid editing files, pushing, merging and commenting. Full access runs only at
the root of a Git work tree. A groomer, or a decider whose card has no task
clone, starts in the project's workspace folder, so the adapter makes that
folder an empty Git repository first.

A decider run ends in one of two ways. The last non-empty line of its reply is
`DECISION: <instruction>`, which goes to the waiting agent, or
`ESCALATE: <why>`, which goes to Decisions as `Decider escalated: <why>`. Any
other reply escalates the same way with the whole reply: no reply, a line with
neither word, both words anywhere in the reply, a marker with no text, or text
after the marker line. A word counts only when no letter, combining mark, digit
or `_` in any script comes before it, so `MUST_ESCALATE:` and `ÉESCALATE:` are
not verdicts. With CherryAgent as the card store, the reply is passed on whole,
however long. A Trello comment holds 16,384 characters, counted over the whole
posted comment. On Trello, the middle of a longer reply is cut, keeping its start
and end. The ask is cut the same way when it alone would fill the comment, and a
note names the thread that has the whole text. A cut never splits an emoji or any
other character outside the Basic Multilingual Plane.

## Check and apply

Run these from the repo root after task-clone is installed. `check` reads all
patch anchors before any files are written. A missing or duplicated anchor
stops installation and appears in Overview when the app runs the check.

```sh
dispatcher="$HOME/Library/Application Support/Cherry Flow/dispatcher"
node kits/native-agents/patch-dispatcher.mjs check "$dispatcher" &&
  node kits/native-agents/patch-dispatcher.mjs apply "$dispatcher"
```

The kit saves the original dispatcher, engine, providers, and overrides files with a
`.before-native-agents` suffix. It also installs `lib/agents.mjs`, replacing one from an earlier kit
when `patch-dispatcher.mjs` lists its SHA-256 in `previousAdapterHashes`; a
change to the adapter adds the hash of the version it replaces. Running
`apply` again leaves matching files and backups untouched. A dispatcher with an
earlier version of the kit gets only the missing edits. An edit can list the
text an earlier version of it installed; that text is replaced by the current
one. It keeps a backup only
when the backup has none of the kit's edits and the edits already installed,
applied to it, give the current file exactly. For `lib/engine.mjs`, they may
give it after the bundled task-clone kit's own upgrade (`patchEngine`) and no
other change: a task-clone upgrade rewrites its own lines in an engine that
already has this kit. The backups still hold the files
from before any version of the kit. A missing backup or any other backup stops
the installation.

## Restore the previous dispatcher

Quit Cherry Flow and stop the dispatcher before restoring the files together.
Use an app build from before this kit so opening it does not reapply the patch.
Let native sessions finish first so the restored dispatcher can continue with
its T3 threads. If dispatcher code changed after installation, reconcile those
edits with the backups first.

```sh
dispatcher="$HOME/Library/Application Support/Cherry Flow/dispatcher"
for file in dispatcher.mjs lib/engine.mjs lib/providers.mjs lib/overrides.mjs; do
  test -f "$dispatcher/$file.before-native-agents" || exit 1
done
for file in dispatcher.mjs lib/engine.mjs lib/providers.mjs lib/overrides.mjs; do
  cp -p "$dispatcher/$file.before-native-agents" "$dispatcher/$file" || exit 1
done
```

The restored dispatcher does not import `lib/agents.mjs`. Keep the backups for
another installation.

## Tests

```sh
node kits/native-agents/test.mjs
```
