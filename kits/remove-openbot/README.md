# Remove-OpenBot kit: the dispatcher in the Cherry Flow folder

This kit moves the dispatcher from `~/OpenBot/scripts/dispatcher` to `~/Library/Application Support/Cherry Flow/dispatcher`, leaves a symlink at the old path, points the three OpenBot helpers (`slot-run.sh`, `slots.conf`, `graphify-card.sh`) at their copies in the new folder's `bin/`, and swaps the launchd job `com.<user>.openbot-dispatcher` for `com.<user>.cherry-flow-dispatcher`. Two dispatchers never run at the same time.

The live dispatcher files are patched at exact anchors when `apply` runs; the repo keeps no copy of them. Tests use the invented files in `fixtures/`.

## Commands

```sh
bash kits/remove-openbot/apply.sh check            # writes nothing; names each failed condition
bash kits/remove-openbot/apply.sh apply            # backup, move, patch, swap the job; prints ON
bash kits/remove-openbot/apply.sh status           # ON, OFF or UNKNOWN <reason>, plus the undo date
bash kits/remove-openbot/apply.sh undo [--force]   # back to OFF from the newest backup
bash kits/remove-openbot/apply.sh retire-trello
```

## The window, step by step

1. Build the new app with `scripts/build-app.sh --dest "$TMPDIR/cf-remove-openbot"` and keep the installed one as `~/Applications/Cherry Flow.app.pre-remove-openbot`.
2. Run `bash kits/remove-openbot/test-mock.sh` from the repo root. It must end with `all steps passed`.
3. Run `"$HOME/OpenBot/scripts/slot-run.sh" --status` and wait until every slot is free and nothing is waiting.
4. Quit the Cherry Flow app.
5. Run `apply.sh check`. Fix every line it prints, then run it again until it exits 0.
6. Run `apply.sh apply`. It prints `ON`. If the new job does not start, it rolls back to the old one by itself and exits 1.
7. Install the app built in step 1 into `~/Applications`, open it and restart CherryAgent.
8. If something fails in the next 7 days: quit Cherry Flow, run `apply.sh undo` (see below), put `Cherry Flow.app.pre-remove-openbot` back and check that `status` says `OFF`. `status` prints the last day as `undo available until <date>`.
9. After 2026-12-23, run `apply.sh retire-trello`.

## Undo

`undo` works only when `status` is `ON` and a complete backup exists in `~/Library/Application Support/Cherry Flow/backups/remove-openbot-<stamp>/`: every file it restores, each as a file or symlink, plus a `written-hashes.sha256` that lists each file the kit wrote. Otherwise it exits 1 and changes nothing, even with `--force`. It checks the hash of each file the kit wrote; if one changed since `apply`, it names each one and exits 1. `undo --force` goes on and puts the backed-up file back over the edit.

Then it boots out the new job and waits until `launchctl print` says it is gone, removes the new plist from `LaunchAgents`, then disables the new label once, moves the folder back to `~/OpenBot/scripts/dispatcher`, puts the patched files, the three helpers and the old plist back from the backup, and enables and bootstraps the old job. It prints `OFF` and exits 0 once the old job is running, or exits 2 if that fails.

Live data stays: `events.jsonl`, `state.json`, `risk-*`, `auto-merge-locks.json` and `dispatcher.lock` move back with the folder unchanged. The backup and `Cherry Flow/slots` are kept.

After the 7 days `undo` still runs the same way; it first prints `warning: undo window ended <date>; undoing anyway` to stderr.
