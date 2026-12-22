# Start Ready tasks from the board or chat

The board's **Start task** action and a chat proposal confirmed with **Apply** ask the local dispatcher to start a Ready card. On its next scheduling pass, the dispatcher gives the request priority over automatic picks and uses the same project limits and builder launch code. The app shows the dispatcher's result.

## Install with the matching app version

Run `check` before installing. The installer saves the previous engine as `engine.mjs.before-ready-task-start`. It stops if the Ready scheduling loop has changed. The installed launch agent picks up the engine change through its existing restart behavior.

```sh
dispatcher="$HOME/Library/Application Support/Cherry Flow/dispatcher"
node kits/ready-task-start/patch-engine.mjs check "$dispatcher/lib/engine.mjs"
node kits/ready-task-start/patch-engine.mjs apply "$dispatcher/lib/engine.mjs"
```

To roll back the kit, restore the saved engine if it is still the version you want to run. The original engine ignores the request directory.

## Test without launching a builder

```sh
node --test kits/ready-task-start/test.mjs
```
