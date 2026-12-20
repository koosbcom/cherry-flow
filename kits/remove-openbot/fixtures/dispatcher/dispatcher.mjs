#!/usr/bin/env node
// OpenBot dispatcher: moves Agents Workflow cards Ready -> Building -> Verifying -> Done/Needs Sergio with no LLM in the loop.
// Stand-in for the kit tests: it does what the move has to keep working (state.json, events.jsonl,
// dispatcher.lock, the Keychain read for Trello) and nothing else. Usage: node dispatcher.mjs [--once] [--config config.json]
import { appendFileSync, existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const DIR = dirname(fileURLToPath(import.meta.url));
const args = process.argv.slice(2);
const once = args.includes("--once");
const ci = args.indexOf("--config");
const cfgPath = ci >= 0 ? resolve(args[ci + 1]) : join(DIR, "config.json");
const cfg = existsSync(cfgPath) ? JSON.parse(readFileSync(cfgPath, "utf8")) : {};
const statePath = join(DIR, cfg.stateFile || "state.json");
const eventsPath = join(DIR, "events.jsonl");
const lockPath = join(DIR, "dispatcher.lock");
const kind = cfg.store?.kind;

const log = (event) => appendFileSync(eventsPath, JSON.stringify({ at: new Date().toISOString(), ...event }) + "\n");

// Only the Trello store needs the Keychain; the result is logged as ok or missing, never the value.
function keychain() {
  if (kind !== "trello") return; // no store.kind means no Keychain read
  const service = cfg.keychain?.service || "";
  for (const account of ["trello-key", "trello-token"]) {
    const r = spawnSync("security", ["find-generic-password", "-s", service, "-a", account, "-w"], { stdio: "ignore" });
    log({ kind: "keychain", account, ok: r.status === 0 });
  }
}

// state.json is written beside itself and renamed on every tick, dry run included, so a reader never sees half a file.
function tick() {
  const state = existsSync(statePath) ? JSON.parse(readFileSync(statePath, "utf8")) : { cards: {} };
  state.lastTick = Date.now();
  const tmp = `${statePath}.tmp-${process.pid}`;
  writeFileSync(tmp, JSON.stringify(state, null, 2));
  renameSync(tmp, statePath);
  log({ kind: "tick", store: kind || "none", cards: Object.keys(state.cards || {}).length });
}

writeFileSync(lockPath, String(process.pid));
keychain();
tick();
if (!once) setInterval(tick, (cfg.pollSeconds ?? 30) * 1000);
