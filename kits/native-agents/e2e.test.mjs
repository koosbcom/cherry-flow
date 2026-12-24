import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = (name) => fileURLToPath(new URL(name, import.meta.url));
const fakeCLIs = here("../../Tests/Fixtures/fake-clis/");
const repo = "example/garden";
const codex = { provider: "codex", model: "default", effort: "medium" };
const claude = { provider: "claudeAgent", model: "opus", effort: "medium" };
const agy = { provider: "antigravity", model: "default", effort: "medium" };
const activities = ["interviewer", "researcher", "planner", "refuter", "question", "brief", "digest", "newTask",
  "builder", "verifier", "decider"];

async function setup(t) {
  const dir = mkdtempSync(join(tmpdir(), "cf-dispatcher-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  cpSync(here("fixtures/"), dir, { recursive: true });
  const home = join(dir, "home");
  const native = join(home, "Library/Application Support/Cherry Flow/bin");
  mkdirSync(native, { recursive: true });
  const previousHome = process.env.HOME;
  process.env.HOME = home;
  t.after(() => {
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
  });
  const log = join(dir, "native.log");
  const limits = join(dir, "limits.json");
  writeFileSync(limits, "[]");
  writeFileSync(join(native, "cherry-flow"), `#!/bin/sh
set -eu
log=${shellQuote(log)}
limits=${shellQuote(limits)}
[ "$1" = agent ]
shift
printf '%s\\n' "$*" >> "$log"
case "$1" in
  limits) cat "$limits" ;;
  new)
    case " $* " in
      *" verify "*) printf '{"thread":"cf-review"}\\n' ;;
      *) printf '{"thread":"cf-builder"}\\n' ;;
    esac ;;
  status) printf '{"state":"idle"}\\n' ;;
  read) printf '{"text":"Native reply"}\\n' ;;
  model) printf '{"instanceId":"codex"}\\n' ;;
  send)
    shift
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --prompt-file ]; then
        [ "$(cat "$2")" = "Plant another row." ]
        printf '{"ok":true}\\n'
        exit
      fi
      shift
    done
    exit 2 ;;
  *) exit 2 ;;
esac
`, { mode: 0o700 });

  const legacyState = join(dir, "legacy-state");
  writeFileSync(legacyState, "running");
  writeFileSync(join(dir, "lib/adapters.mjs"), `
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
const dir = ${JSON.stringify(dir)};
export function t3Cli({ t3ctl }) {
  const run = (cmd, id = "") => execFileSync(t3ctl, [cmd, id], {
    encoding: "utf8", env: {
      PATH: "/usr/bin:/bin", HOME: ${JSON.stringify(home)}, FAKE_LOG: dir,
      FAKE_CLIS: ${JSON.stringify(fakeCLIs)}, FAKE_FIXTURES: dir,
      FAKE_T3_STATE: readFileSync(${JSON.stringify(legacyState)}, "utf8"),
    },
  }).trim();
  return { start: () => run("new"), limits: async () => [],
    status: (id) => JSON.parse(run("status", id)), read: (id) => run("read", id),
    send: (id) => run("send", id),
  };
}
export const ghCli = () => ({});
export const envCheck = () => ({});
`);
  execFileSync(process.execPath, [here("patch-dispatcher.mjs"), "apply", dir]);
  const { dispatcher, validate } = await import(pathToFileURL(join(dir, "dispatcher.mjs")));
  const overrides = await import(pathToFileURL(join(dir, "lib/overrides.mjs")));
  const state = { cards: {} };
  const comments = [];
  const cards = { ready: [], building: [], done: [], comment: async (text) => comments.push(text) };
  const config = { repo: { builder: claude, verifier: codex }, t3ctl: join(fakeCLIs, "t3ctl") };
  const createCard = (id, shortLink) => ({ id, shortLink, clone: { path: dir } });
  return {
    dir, cards, state, config, comments, limits, legacyState, overrides, validate, createCard,
    engine: (now) => dispatcher({ cards, state, cfg: config, now }),
    nativeCalls: () => readFileSync(log, "utf8").trim().split("\n"),
    legacyCalls: () => readFileSync(join(dir, "t3ctl.args"), "utf8").trim().split("\n"),
  };
}

function shellQuote(value) {
  return "'" + value.replaceAll("'", "'\\''") + "'";
}

test("S2 the dispatcher starts a Codex review of Codex's own work from the saved overrides", async (t) => {
  const f = await setup(t);
  const file = join(f.dir, "dispatcher-overrides.json");
  writeFileSync(file, JSON.stringify({
    connectedProviders: ["codex"],
    models: Object.fromEntries(activities.map((activity) => [activity, codex])),
    fallback: Object.fromEntries(activities.map((activity) => [activity, [codex]])),
  }));
  const { mergeOverrides, settingsFor, cardRc } = f.overrides;
  const merged = mergeOverrides({ repos: { [repo]: f.config.repo }, fallback: {} }, JSON.parse(readFileSync(file, "utf8")));
  const rc = cardRc(merged, repo, settingsFor(merged, repo));
  f.validate({ [repo]: rc });
  Object.assign(f.config, merged, { repo: rc });
  const card = f.createCard("new", "CF-1");
  f.cards.ready.push(card);
  const engine = f.engine();
  await engine.tick();
  const saved = f.state.cards.new;
  assert.equal(saved.builder, "cf-builder");
  await engine.review(card, { ...saved, repo }, rc, "Check the thyme.");
  assert.deepEqual(f.comments, ["Builder started: thread cf-builder", "Verifier started: thread cf-review"]);
  const starts = f.nativeCalls().filter((call) => call.startsWith("new "));
  assert.equal(starts.length, 2);
  assert.ok(starts.every((call) => call.includes("--provider codex")));
});

test("S4 exhausted builders get one comment across ticks and launch at the first reset", async (t) => {
  const f = await setup(t);
  const resetAt = "2026-12-24T16:00:00.000Z";
  const reset = Date.parse(resetAt);
  let now = reset - 31_000;
  writeFileSync(f.limits, JSON.stringify([
    { id: "cf-claude", provider: claude.provider, resetAt: new Date(reset + 60_000).toISOString() },
    { id: "cf-codex", provider: codex.provider, resetAt },
    { id: "cf-agy", provider: agy.provider, resetAt: new Date(reset + 30_000).toISOString() },
  ]));
  f.config.repo.fallbacks = { builder: [codex, agy] };
  f.cards.ready.push(f.createCard("new", "CF-2"));
  const engine = f.engine(() => now);
  await engine.tick();
  await engine.tick();
  assert.deepEqual(f.comments, [`Waiting for quota until ${resetAt}`]);
  assert.deepEqual(f.nativeCalls(), ["limits", "limits"]);
  assert.deepEqual(f.state.cards, {});

  now = reset;
  await engine.tick();
  assert.equal(f.state.cards.new.builder, "cf-builder");
  assert.deepEqual(f.comments, [`Waiting for quota until ${resetAt}`, "Builder started: thread cf-builder"]);
  assert.ok(f.nativeCalls().some((call) => call.startsWith("new ") && call.includes("--provider codex")));
  assert.deepEqual(f.state.quotaWaits, {});
});

test("S5 dispatcher ticks keep the old card on t3ctl and route the new card and correction to Cherry Flow", async (t) => {
  const f = await setup(t);
  const old = f.createCard("old", "CF-3");
  const modern = f.createCard("new", "CF-4");
  f.state.cards.old = { builder: "t3-existing" };
  f.cards.ready.push(modern);
  f.cards.building.push(old);
  const engine = f.engine();
  await engine.tick();
  assert.equal(f.state.cards.new.builder, "cf-builder");
  assert.deepEqual(f.legacyCalls(), ["--- invocation ---", "arg: status", "arg: t3-existing"]);

  f.cards.ready.pop();
  f.cards.building.push(modern);
  writeFileSync(f.legacyState, "idle");
  await engine.tick();
  await engine.sendTaskBuilder(f.state.cards.new, "send back", "Plant another row.");
  const legacyThroughDone = f.legacyCalls();
  assert.deepEqual(legacyThroughDone, [
    "--- invocation ---", "arg: status", "arg: t3-existing",
    "--- invocation ---", "arg: status", "arg: t3-existing",
    "--- invocation ---", "arg: read", "arg: t3-existing",
  ]);
  f.cards.building.shift();
  f.cards.done.push(old);
  await engine.tick();
  assert.deepEqual(f.legacyCalls(), legacyThroughDone);
  const calls = f.nativeCalls().filter((call) => call !== "limits");
  assert.equal(calls.filter((call) => call.startsWith("new ")).length, 1);
  assert.ok(calls[0].includes("CF-4"));
  assert.ok(calls.some((call) => call.startsWith("send --thread cf-builder ")));
  assert.ok(calls.slice(1).every((call) => call.includes("--thread cf-builder")));
});
