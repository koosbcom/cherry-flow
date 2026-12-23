import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { test } from "node:test";

const fixture = `export function makeEngine(ctx) {
  const { cfg, state, trello, t3, save, log } = ctx;
  const dry = !!cfg.dryRun;
  const rcOf = () => ({ verifier: { provider: "codex" } });
  const providers = ctx.providers;
  const pi34Scoped = (s) => s.scoped;
  const L = { done: "Done", discarded: "Discarded" };
  async function tick() {
    const cards = ctx.cards;
    for (const [id, s] of Object.entries(state.cards)) {
      if (ctx.resume) await t3.send(s.builder, "retry");
    }
  }
  return { tick };
}`;

const installer = fileURLToPath(new URL("./patch-engine.mjs", import.meta.url));
const socket = "/tmp/test-board.sock";
const card = "CF-12";
const before = { thread: "builder-thread", selection: "codex/test-builder" };
const next = "antigravity/test-alternate";
const approvedBy = "Alex Example";

async function setup(t) {
  const root = await mkdtemp(join(tmpdir(), "chat-builder-model-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const lib = join(root, "lib");
  await mkdir(lib);
  const engine = join(lib, "engine.mjs");
  await writeFile(engine, fixture);
  execFileSync(process.execPath, [installer, "check", engine]);
  assert.equal(await readFile(engine, "utf8"), fixture);
  execFileSync(process.execPath, [installer, "apply", engine]);
  const patched = await readFile(engine, "utf8");
  execFileSync(process.execPath, [installer, "apply", engine]);
  assert.equal(await readFile(engine, "utf8"), patched);
  const { makeEngine } = await import(pathToFileURL(engine));
  const calls = { switched: [], sends: [], comments: [] };
  const thread = { instanceId: "codex", model: "test-builder" };
  const status = { state: "error", queued: 0, pendingRequests: 0 };
  const state = { builder: before.thread, decider: "decision-thread", phase: "asking" };
  const ctx = {
    cfg: { store: { kind: "cherry", socket } },
    state: { cards: { [card]: state } },
    cards: { [card]: { id: card, shortLink: card, list: "Needs you" } },
    providers: { on: true, hasIndependentReviewer: async () => true },
    t3: {
      modelSelection: async id => { assert.equal(id, before.thread); return { ...thread }; },
      status: async () => status,
      switchTo: async (id, { provider, model }) => {
        calls.switched.push(id);
        Object.assign(thread, { instanceId: provider, model });
      },
      send: async (id) => calls.sends.push([id, thread.instanceId, thread.model]),
    },
    trello: {
      comments: async () => calls.comments.map(text => ({ data: { text } })),
      comment: async (id, text) => { assert.equal(id, card); calls.comments.push(text); },
    },
    save: () => {},
    log: () => {},
  };
  const hub = makeEngine(ctx);
  async function apply(overrides = {}) {
    const id = randomUUID();
    const path = join(root, "model-change-requests", id);
    await writeFile(path + ".request.json", JSON.stringify({ card, socket, before, model: next, approvedBy, expiresAt: Date.now() + 60_000, ...overrides }));
    await hub.tick();
    return JSON.parse(await readFile(path + ".result.json", "utf8"));
  }
  return { ...hub, apply, calls, ctx, state, status, thread };
}

test("selection stays unchanged without Apply, then the next builder run uses the confirmed provider", async t => {
  const hub = await setup(t);
  await hub.tick();
  assert.deepEqual(hub.calls.switched, []);
  assert.deepEqual(hub.calls.comments, []);
  assert.equal(await hub.apply(), "changed");
  assert.deepEqual(hub.calls.switched, [before.thread]);
  assert.deepEqual(hub.calls.sends, []);
  assert.deepEqual(hub.state.authors, ["codex", "antigravity"]);
  assert.equal(hub.state.decider, "decision-thread");
  assert.match(hub.calls.comments[0], /Alex Example changed the builder model in Chat from codex\/test-builder to antigravity\/test-alternate at \d{4}-\d{2}-\d{2}T/);
  assert.equal(await hub.apply(), "stale");
  hub.ctx.resume = true;
  await hub.tick();
  assert.deepEqual(hub.calls.sends, [[before.thread, "antigravity", "test-alternate"]]);
  assert.equal(hub.calls.comments.length, 1);
});

test("dispatcher refuses changes when the prior selection or builder thread differs", async t => {
  const hub = await setup(t);
  assert.equal(await hub.apply({ before: { ...before, thread: "other-thread" } }), "stale");
  hub.thread.model = "changed-after-read";
  assert.equal(await hub.apply(), "stale");
  assert.deepEqual(hub.calls.switched, []);
  assert.deepEqual(hub.calls.comments, []);
});

test("dispatcher refuses active, queued, scoped and review-incompatible switches", async t => {
  const hub = await setup(t);
  hub.status.state = "running";
  assert.equal(await hub.apply(), "busy");
  hub.status.state = "idle";
  hub.status.queued = 1;
  assert.equal(await hub.apply(), "busy");
  hub.status.queued = 0;
  hub.state.scoped = true;
  assert.equal(await hub.apply(), "unavailable");
  hub.state.scoped = false;
  hub.ctx.providers.hasIndependentReviewer = async () => false;
  assert.equal(await hub.apply(), "noReviewer");
  assert.deepEqual(hub.calls.switched, []);
  assert.deepEqual(hub.calls.comments, []);
});

test("failed history writes retry without switching a second time", async t => {
  const hub = await setup(t);
  const comment = hub.ctx.trello.comment;
  hub.ctx.trello.comment = async () => { throw new Error("temporary store error"); };
  assert.equal(await hub.apply(), "auditPending");
  assert.equal(typeof hub.state.chatModelAudit, "string");
  hub.ctx.trello.comment = comment;
  await hub.tick();
  assert.equal(hub.state.chatModelAudit, undefined);
  assert.equal(hub.calls.comments.length, 1);
  assert.deepEqual(hub.calls.switched, [before.thread]);
});

test("records the confirmed change after a dispatcher restart without issuing another switch", async t => {
  const hub = await setup(t);
  hub.state.chatModelPending = { id: randomUUID(), before, model: next, approvedBy, changedAt: "2026-01-02T03:04:05.000Z" };
  Object.assign(hub.thread, { instanceId: "antigravity", model: "test-alternate" });
  await hub.tick();
  assert.deepEqual(hub.calls.switched, []);
  assert.deepEqual(hub.state.authors, ["codex", "antigravity"]);
  assert.equal(hub.state.chatModelPending, undefined);
  assert.equal(hub.calls.comments.length, 1);
});

test("a switch that does not change T3 selection does not report success or write history", async t => {
  const hub = await setup(t);
  hub.ctx.t3.switchTo = async () => {};
  assert.equal(await hub.apply(), "failed");
  assert.equal(hub.state.chatModelPending, undefined);
  assert.deepEqual(hub.calls.comments, []);
});
