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

The restored dispatcher does not import `lib/agents.mjs` or `lib/operator.mjs`.
Keep the backups for another installation.

## Operator

The Operator answers a card's technical questions with evidence, so they never
reach the owner. It runs only for a project whose `project-rules.json` entry has
`operator: true`; the rule is off by default, and off, every question reaches
the owner as before. CherryCore holds the same contract in
`Sources/CherryCore/OperatorRuns.swift`, and its tests read the examples below
from this file.

### Runs file

`~/Library/Application Support/Cherry Flow/operator/runs.jsonl` holds one JSON
object per line. Only the dispatcher writes it, always by appending. Keys: `v`
(1), `id`, `card`, `project`, `repo`, `at` and `endedAt` (ISO 8601), `question`,
`outcome` (`answered`, `escalated`, `timedOut` or `failed`), `category`,
`reason`, `evidence` (strings), `answer`, `recommendation`, `options`
(strings), `split`, `thread` and `board`. `board` is optional: the canonical
id of the card's board (the card's `idBoard`), so the app can tell the card
`CF-9001` on one board from `CF-9001` on another; `v` stays 1 with it. The
app offers 'Change this' only for a run whose `board` is the open board, so a
line without it shows but can't be corrected from the Operator screen. Each line is one strict JSON object (no
trailing commas), and times are `YYYY-MM-DDTHH:MM:SS[.fff](Z|±HH:MM)`. Readers
skip a line they can't read, such as a half-written last line or an impossible
date.

```json operator-run
{"v":1,"id":"op-1","card":"CF-9001","project":"Storefront","repo":"acme/web","at":"2026-12-27T14:00:00.000Z","endedAt":"2026-12-27T14:04:30.000Z","question":"Use the existing retry helper or add a new one?","outcome":"answered","category":null,"reason":"The repo already has a retry helper with tests.","evidence":["Sources/Net/Retry.swift:12 retry(times:delay:)"],"answer":"Use the existing retry helper.","recommendation":null,"options":[],"split":null,"thread":"cf-1234","board":"5f00000000000000000000a1"}
```

### Agent output

The Operator ends with exactly one of two forms. A decision needs at least one
evidence line:

```text operator-agent-decision
DECISION: Use the existing retry helper.
EVIDENCE:
- Sources/Net/Retry.swift:12 retry(times:delay:) is used by three callers.
- Tests/NetTests/RetryTests.swift covers it.
```

An escalation needs a category, at least one evidence line, a recommendation
and at least one option;
`SPLIT:` is optional:

```text operator-agent-escalate
ESCALATE: Charge the new export by page or by file?
CATEGORY: product
EVIDENCE:
- Sources/Export/Exporter.swift:40 writes one file per order.
RECOMMENDATION: Charge by file; pages vary too much between customers.
OPTIONS:
- Charge by file
- Charge by page
SPLIT: Ship export without billing first, then a card for billing.
```

### Card comment and ask

An answer becomes this card comment, and the card goes on:

```text operator-answer
Operator answer: Use the existing retry helper.
Evidence:
- Sources/Net/Retry.swift:12 retry(times:delay:) is used by three callers.
- Tests/NetTests/RetryTests.swift covers it.
```

An escalation becomes this ask to the owner. The app shows one button per
numbered option, and `Split:` adds a button that opens the project's Chat with
the proposal filled in. An ask without `Recommendation:` or without `Options:`
is not the Operator's, and neither is one without `Why it is yours:` or an
`Evidence:` line. Each ask and each answer is read on its own: a second one in
the same text never fills in a field the first one lacks:

```text operator-escalation
Operator escalated: Charge the new export by page or by file?
Why it is yours: product
Evidence:
- Sources/Export/Exporter.swift:40 writes one file per order.
Recommendation: Charge by file; pages vary too much between customers.
Options:
1. Charge by file
2. Charge by page
Split: Ship export without billing first, then a card for billing.
```

### What stays with the owner

These categories are always the owner's, and anything unsure escalates:

- `product`: what the product does, its text and its scope.
- `cost`: money, paid services and quotas.
- `security`: access, secrets and security limits.
- `data`: production data, migrations that drop data, and privacy.
- `review-findings`: an answer that drops a review finding (`drop F<n>`) is
  only a recommendation, never an answer.
- `unsure`: the Operator is not sure the question is technical.

Locked tests, production, releases, merges to main, stage approvals and
discarding cards are the owner's too; the Operator escalates them under the
closest category.

### Module

`operator.mjs` holds the parts that don't need the dispatcher; the
dispatcher installs it next to `lib/agents.mjs` as a whole file.

- `operatorOn({support, repo, business})` finds the repo's project as the
  feature auto-merge kit does and reads `project-rules.json` on every call.
  Only `operator: true` turns it on; a missing file, a missing key or broken
  JSON leaves it off.
- `operatorPrompt({ask, kind, findings, decisions})` asks for quoted evidence,
  lists the owner's categories, says to escalate in doubt and fixes the two
  output forms.
- `parseOperator(text, ask)` reads the one `DECISION:` or `ESCALATE:` form to
  the end of the text, strictly; prose may come before it. Anything else, two
  forms in one output (a decorated line such as `**ESCALATE:**` or
  `decision:` counts as a form), a form without evidence or an unknown
  category included, escalates as `unsure` without a recommendation. A decision that matches `drop F<n>` escalates as
  `review-findings` with the decision as the recommendation.
- `formatAnswer` and `formatEscalation` write the comment and the ask above.
  An escalation leaves out the sections it has no content for, so an `unsure`
  one reaches the owner as a plain question. Line breaks inside a field become
  spaces; other spacing is kept.
- `appendRun(support, record)` appends one line to `operator/runs.jsonl`.
  `pruneRuns(support, now)` drops lines whose `at` is a valid time in the form
  above and more than 90 days old, at most once per local day (the day is kept
  in `operator/runs.pruned`), through a temporary file and a rename. Every
  other line stays byte for byte, unreadable ones included (a line that starts
  with a BOM is unreadable).

### Quiet window

While the Operator works on a question, the dispatcher keeps it quiet: the
card's state holds `s.operator.until`, an absolute ISO 8601 time 60 minutes
after the run started. A restart never extends it. After that time the question
reaches the owner as before.

### In the dispatcher

The kit installs `operator.mjs` as `lib/operator.mjs`, as it installs
`lib/agents.mjs`, and refuses to replace a `lib/operator.mjs` with other
contents. The engine changes only where a question goes to the decider:

- `decide()` reads the rule on every new question (`operatorOn` with the
  card's repo and project). With the rule on, the decider's session starts with
  `operatorPrompt` in place of the decider's prompt, and the card's state gets
  `s.operator = { until, startedAt }`, saved together with the `deciding` phase,
  so a restart from that checkpoint lands in `deciding` with its deadline.
  Everything else is the decider's: `providers.pick("decider", …)`, the quota
  wait, the `maxDecisions` and `maxRulings` caps (a question past the cap
  reaches the owner without the Operator) and the session swap. The same
  question started again, after a session swap or a quota retry, keeps its
  window and does not count as a second decision.
- The deadline holds on every path: the `deciding` step checks it first, a
  quota retry of the same question checks it before starting a replacement,
  and a reply is checked again after it is read. Past `until` (or with an
  unreadable `until`), the session stops, any quota wait for the question ends,
  and the question reaches Decisions as the plain question, as it does today.
- When the session is idle, `parseOperator` reads its output. An answer is
  posted as the `Operator answer:` comment (`formatAnswer`) and goes to the
  waiting agent as a decider's `DECISION:` does (`Answer from the Operator:
  <answer>`), so nothing is asked and the app notifies nothing. An escalation
  goes to Decisions through the usual ask, whose text is the `formatEscalation`
  block; the agent is not resumed. On Trello, an answer comment or an ask longer
  than a comment has its longest fields cut (and, past that, its last evidence
  items and options dropped), keeping every section in order; with CherryAgent
  it goes whole. The run line keeps every field whole.
- The end of a run is safe to replay. Its outcome is saved before anything is
  posted, and each step (settle, comment, answer to the agent, ask) is saved as
  it is done, so a restart finishes what is left and never reads the reply
  again. A post that fails leaves the card in `deciding` to try again. The
  answer to a native (`cf-`) agent is sent with the run id as its delivery ID
  (`cherry-flow agent send --delivery ID`, through `t3.withDelivery` in
  `lib/agents.mjs`). CherryAgent keeps the ID in the user event it saves
  before delivery, and when that session already has a user event with the ID
  it answers ok and sends nothing. So the dispatcher sends again after a
  restart or a lost reply, and the card moves on only after an ok. Threads
  that are not `cf-` are sent as before, without the ID.
- Every run that ends writes one line to `operator/runs.jsonl` with `appendRun`,
  never two with the same `id`: `answered`, `escalated`, `timedOut`, or `failed`
  when the session fails or the question leaves the Operator another way (a
  replacement interrupted by a restart, an override), which is recorded in the
  same step. A session swap is not an end, so a swapped run writes one line.
  The line carries `board`, the card's `idBoard`, when the card has one. A
  write that fails is logged and never stops the card.
- Each tick runs `pruneRuns`, which works at most once per local day.

With the rule off, none of this runs: the same question gives the same
comments, state and agent calls as the engine without the Operator. The engine
reads the rule and the runs under `~/Library/Application Support/Cherry Flow`;
tests set `cfg.supportDir` instead.

## Tests

```sh
node kits/native-agents/test.mjs
node kits/native-agents/e2e.test.mjs
```

`e2e.test.mjs` applies the kit to a copy of the fixture dispatcher and runs it
against a fake `cherry-flow agent`. Its Operator scenarios (S1, S3, S4) write
the run lines, the S1 comments and the S3 ask into
`Tests/CherryCoreTests/Fixtures/operator/dispatcher-*` and fail when they
differ; CherryCore's `OperatorEndToEndTests` and CherryStore's
`OperatorRemoteTests` read those same files. S1 feeds the kit
`project-rules-on.json`, which `OperatorEndToEndTests` checks is what the app
writes with the Operator on. After a deliberate change to what the dispatcher
writes, run `UPDATE_OPERATOR_FIXTURES=1 node kits/native-agents/e2e.test.mjs`
and review the fixture diff.
