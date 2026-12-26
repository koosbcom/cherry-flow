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
prompt on the same commit, and the review round does not advance. The decider
gets the same question, and that question does not count as a second decision.
The dispatcher writes a line to `events.jsonl` with the lost and new session
IDs. It replaces a session once per step. If the new session is also lost, the
dispatcher stops the card in Needs you, as it did before. Builder sessions and
other agent errors work as before.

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
earlier version of the kit gets only the missing edits. Its backups still hold
the files from before any version of the kit.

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
