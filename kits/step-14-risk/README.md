# Step 14 kit: PR risk and auto-merge in the dispatcher

This kit puts the risk hook (`lib/riskHook.mjs`) into the dispatcher. After it, every merge the dispatcher makes to `main` goes through `cherry-risk`: the CLI rates the PR, keeps its risk comment fresh, and the merge happens only when the CLI says so, and only at the commit it rated.

## What changes

In the dispatcher folder (`DISPATCHER_DIR`, by default `~/Library/Application Support/Cherry Flow/dispatcher`):

- `lib/riskHook.mjs` is copied in from this kit.
- `lib/engine.mjs` is patched at five exact anchors. Each anchor must appear exactly once, or nothing is written:

| Anchor | Where | Change |
|---|---|---|
| A1 | the line starting `import { repoOf, businessOf as businessOfTitle,` | before it: imports `createRiskHook`, `core.mjs` as the namespace `riskCore`, and works out `RISK_DISPATCHER_DIR` (the folder above `lib/`, from the engine's `import.meta.url`) |
| A2 | `  async function tick() {` | before it: `const riskHook = createRiskHook({ cfg, gh, say, log, rcOf, dir: RISK_DISPATCHER_DIR, autoMergeAllowed: riskCore.autoMergeAllowed })`; first line inside it: `await riskHook.tick(state.cards)` |
| A3 | the `if (rc.mergeOnGreen) {` block that merges with "Verifier PASS, level A, CI green" | replaced by `riskHook.gateAndMerge(card, s, pr)`: finish when merged, return while waiting |
| A4 | the "Sergio ask: approve to ship" line | the hook's reason (`g.askSuffix`) is added to the end of the ask |
| A5 | `if (rcOf(s).mergeOnGreen) await mergeIfGreen(card, s, pr);` | replaced by the same gate |

Untouched: the merge into `feature/*` branches (the `if (s.base && s.base.startsWith("feature/"))` block) and the stage and promote paths. The hook also writes `auto-merge-locks.json` in the dispatcher folder, listing the repos the owner rule (`autoMergeAllowed` in `lib/core.mjs`) refuses.

The patch names (`riskCore`, `RISK_DISPATCHER_DIR`, `riskFileURLToPath`) are chosen so they cannot collide with what the engine already imports, `autoMergeAllowed` included.

## Commands, in order

```sh
kits/step-14-risk/apply.sh check     # writes nothing
kits/step-14-risk/apply.sh apply     # backup, copy, patch
scripts/build-app.sh                 # installs Cherry Flow.app, which carries cherry-risk
```

- `check` confirms three things and names each one that fails, one stderr line each:
  - the anchors: `A<n> missing: <anchor start>`, `A<n> found <k> times, expected 1`, or `already patched (createRiskHook present)`;
  - `lib/core.mjs` exports `autoMergeAllowed`: else `core.mjs: autoMergeAllowed not exported`;
  - `CHERRY_RISK_BIN` is executable: else `cherry-risk not executable: <path>`.
- `apply` runs the same checks and stops before the backup or the copy if any fails. Otherwise it backs up `lib/engine.mjs` to `backup-step14-<date>-<time>/lib/engine.mjs` inside the dispatcher folder, copies `lib/riskHook.mjs`, and patches the engine all at once (it writes a temporary file beside it and renames it).
- `status` says whether the engine is patched, whether `riskHook.mjs` is present, the newest backup, and where `cherry-risk` is.

Restart the dispatcher after `apply` and after `undo` so it loads the new engine.

## cherry-risk

`CHERRY_RISK_BIN` points at the CLI, by default `~/Applications/Cherry Flow.app/Contents/MacOS/cherry-risk`. `check` and `apply` look there. At run time the hook takes the CLI from `cfg.cherryRisk` in the dispatcher's config, then `CHERRY_RISK_BIN`, then the app. If the CLI is missing, the hook logs it once, writes no risk comments and merges nothing; the card is asked about as before, with "Not eligible: cherry-risk not found".

## Undo

```sh
kits/step-14-risk/apply.sh undo
```

It puts back `lib/engine.mjs` from the newest `backup-step14-*` byte for byte and deletes `lib/riskHook.mjs`. The backup folder stays. `patch-engine.mjs undo <engine.mjs> [backup]` does the engine part alone.

## Repos with mergeOnGreen

Repos with `mergeOnGreen` in the dispatcher config stay on. They now merge through the new gate: the hook merges them with a merge commit (`--merge`) when `cherry-risk` says the PR is eligible, at the head it rated. When the CLI says the PR is still getting there, the card waits quietly; after six such gates in a row, or when it is not eligible, the card asks as before, with the reason added.

## Proof without the app

```sh
node --test kits/step-14-risk/test/
bash kits/step-14-risk/test-mock.sh
```

Both run against `fixtures/dispatcher/`, an invented engine and core with the same five anchors, copied to a temporary folder, with `test/fake-cherry-risk.mjs` as the CLI. `test-mock.sh` runs `check`, `apply`, one tick of the patched engine with fakes, `undo`, and a final `cmp` that proves the engine is back to its original bytes. Running `check` against the real dispatcher is a step of the local stage, not of these tests.
