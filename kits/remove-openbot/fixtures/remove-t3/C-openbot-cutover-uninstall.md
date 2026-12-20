# Example spec C: cutover and uninstall

## 2. Current system
- **Scripts:** `scripts/cleanup.py`, `scripts/slot-run.sh` (the run cap).
- `cleanup.py` reads `~/OpenBot/scripts/dispatcher/state.json`.

## 9. Rollout & rollback — master runbook
6. Check the board.
7. Stop the dispatcher (`bash ~/OpenBot/scripts/dispatcher/install.sh stop`). Check: no dispatcher process.
8. `~/OpenBot/scripts/slot-run.sh --status` shows all free.
13. Start the dispatcher (`install.sh live`). Check: first tick runs.
> history: step 7 used to read `bash ~/OpenBot/scripts/dispatcher/install.sh stop`.

**Rollback**
1. `bash ~/OpenBot/scripts/dispatcher/install.sh stop`, then `launchctl bootout gui/$UID/com.__USER__.openbot-dispatcher`.
