# Example spec B: dispatcher (kit for `~/OpenBot/scripts/dispatcher`)

## 2. Current system
Paths are under `~/OpenBot/scripts/dispatcher/` (live; ignore every `backup*`).
- The job is `com.__USER__.openbot-dispatcher` (plist `~/Library/LaunchAgents/com.__USER__.openbot-dispatcher.plist`).
- Heavy runs go through `~/OpenBot/scripts/slot-run.sh <command>`.
> history: until the move the dispatcher lived in `~/OpenBot/scripts/dispatcher` as `com.__USER__.openbot-dispatcher`.

Run tests in a copy: `cp -R ~/OpenBot/scripts/dispatcher "$TMPDIR/dsp" && cd "$TMPDIR/dsp"`.

## 10. Definition of Done
- [ ] `grep -rnE 'T3' ~/OpenBot/scripts/dispatcher/{dispatcher.mjs,lib,README.md}` prints nothing.
- [ ] `launchctl print gui/$UID/com.__USER__.openbot-dispatcher` shows `state = running`.
