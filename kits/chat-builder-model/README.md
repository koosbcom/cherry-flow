# Change a card's builder model from chat

The app submits a local dispatcher request after Apply is confirmed. The dispatcher compares the builder thread and its current T3 selection with the proposal before switching. It accepts stopped builders with no queued work or pending requests, keeps the same thread, and records the approver's macOS name and the time of the switch in the card history. The next run in that thread uses the new selection. Cards that have never started have no builder thread to switch.

Install the kit alongside the matching app using the dispatcher with provider routing and independent reviewer support. The installer saves the previous engine as `engine.mjs.before-chat-builder-model`. Check compatibility before installing.

```sh
dispatcher="$HOME/Library/Application Support/Cherry Flow/dispatcher"
node kits/chat-builder-model/patch-engine.mjs check "$dispatcher/lib/engine.mjs"
node kits/chat-builder-model/patch-engine.mjs apply "$dispatcher/lib/engine.mjs"
```

To roll back, restore the saved engine if it is still the version you intend to run.

```sh
node --test kits/chat-builder-model/test.mjs
```
