# Resume tasks waiting for a merged PR

On its next cycle, the dispatcher resumes parked builders whose PR merge it already confirmed. It matches the full GitHub PR URL and uses the existing wait step to send the builder one message. The card log names the merged PR. GitHub polling still runs every 30 minutes by default for waits without a confirmed merge.

The dispatcher records confirmations in its card state, so a restart between cycles preserves them. Waits and merge confirmations already in progress at installation can still resolve through the normal poll.

## Check and install

Run the read-only check against the dispatcher engine. If the feature auto-merge kit is part of the same installation, apply it before this kit.

```sh
dispatcher="$HOME/Library/Application Support/Cherry Flow/dispatcher"
node kits/dispatcher-merge-wake/patch-engine.mjs check "$dispatcher/lib/engine.mjs"
node kits/dispatcher-merge-wake/patch-engine.mjs apply "$dispatcher/lib/engine.mjs"
```

The installer saves the original as `engine.mjs.before-dispatcher-merge-wake`. Restore it to roll back if no later engine changes need to be preserved.

## Test

```sh
node --test kits/dispatcher-merge-wake/wake.test.mjs
CF_TEST_DISPATCHER="$dispatcher" node --test kits/dispatcher-merge-wake/wake.test.mjs
```

The second command tests a temporary copy of the installed engine with fake GitHub, card and builder adapters.
