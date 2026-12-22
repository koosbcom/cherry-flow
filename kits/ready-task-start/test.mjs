import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { test } from "node:test";
import { patchEngine } from "./patch-engine.mjs";

const fixture = `export function makeEngine(ctx) {
  const { state, cfg, trello, startCard, log = () => {} } = ctx;
  const dry = !!cfg.dryRun;
  async function tick() {
    const L = { ready: "Ready", building: "Building" };
    const cards = (await trello.lists())[0].cards;
    const ready = cards.filter(c => !state.cards[c.id]).map(c => ({ ...c, list: L.ready }));
    const businessOf = () => "orchard";
    const repoOf = (desc) => desc;
    const claimable = (_, repo) => repo === "orchard/shop";
    const active = () => Object.values(state.cards).length;
    const save = () => {};
    for (const c of ready) {
      const b = businessOf(c.name);
      if (c.onHold) continue;
      if (active(b) >= (cfg.wip[b] ?? 0)) continue;
      try { await startCard(c); } catch (e) { log({ card: c.shortLink, error: \`start: \${e.message}\` }); }
      save();
    }
  }
  return { tick };
}`;

const socket = "/tmp/sample-board.sock";
const activity = "2026-12-01T10:00:00.123Z";
const installer = fileURLToPath(new URL("./patch-engine.mjs", import.meta.url));

function install(engine) {
  execFileSync(process.execPath, [installer, "apply", engine]);
}

async function setup(t, wip = 1, { prepareInbox = true, dryRun = false, store = { kind: "cherry", socket } } = {}) {
  const root = await mkdtemp(join(tmpdir(), "ready-task-start-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const lib = join(root, "lib");
  const inbox = join(root, "start-requests");
  await mkdir(lib);
  if (prepareInbox) await mkdir(inbox);
  const engine = join(lib, "engine.mjs");
  await writeFile(engine, fixture);
  install(engine);
  const { makeEngine } = await import(pathToFileURL(engine));
  const cards = ["CF-21", "CF-22"].map(id => ({ id, shortLink: id, name: "[Orchard] Build checkout", desc: "orchard/shop", dateLastActivity: activity }));
  const starts = [];
  const options = {
    state: { cards: {} },
    cfg: { wip: { orchard: wip }, store, dryRun },
    trello: { lists: async () => [{ name: "Ready", cards }] },
    startCard: async (card) => {
      starts.push(card.id);
      options.state.cards[card.id] = { builder: "fake-thread" };
      card.list = "Building";
    },
  };
  async function request(card, overrides = {}) {
    const id = randomUUID();
    const path = join(inbox, id + ".request.json");
    const data = { card, cardActivity: Date.parse(activity), socket, expiresAt: Date.now() + 60_000, ...overrides };
    await writeFile(path, JSON.stringify(data));
    return {
      path,
      result: async () => JSON.parse(await readFile(join(inbox, id + ".result.json"), "utf8")),
    };
  }
  return { ...makeEngine({ ...options, startCard: card => options.startCard(card) }), inbox, request, cards, starts, options };
}

test("startup makes a fresh inbox available before a Ready card is requested", async t => {
  const hub = await setup(t, 1, { prepareInbox: false });
  assert.equal((await stat(hub.inbox)).mode & 0o777, 0o700);
  const request = await hub.request("CF-22");
  await hub.tick();
  assert.equal(await request.result(), "started");
  assert.deepEqual(hub.starts, ["CF-22"]);
});

test("startup leaves the inbox absent for a dry run or a Trello store", async t => {
  const dry = await setup(t, 1, { prepareInbox: false, dryRun: true });
  const trello = await setup(t, 1, { prepareInbox: false, store: { kind: "trello" } });
  for (const hub of [dry, trello]) {
    await assert.rejects(stat(hub.inbox), { code: "ENOENT" });
  }
});

test("manual start takes the open slot before automatic starts and starts a card only once", async t => {
  const hub = await setup(t);
  const first = await hub.request("CF-22");
  const duplicate = await hub.request("CF-22");
  await hub.tick();
  assert.deepEqual([await first.result(), await duplicate.result()].sort(), ["alreadyTracked", "started"]);
  assert.deepEqual(hub.starts, ["CF-22"]);

  const full = await hub.request("CF-21");
  await hub.tick();
  assert.equal(await full.result(), "projectFull");
  assert.deepEqual(hub.starts, ["CF-22"]);
});

test("checks the fresh Ready list and preserves project admission guards", async t => {
  const hub = await setup(t, 5);
  const missing = await hub.request("CF-91");
  const changed = await hub.request("CF-21", { cardActivity: Date.parse(activity) - 1 });
  const held = await hub.request("CF-22");
  hub.cards[1].onHold = true;
  await hub.tick();
  assert.equal(await missing.result(), "notReady");
  assert.equal(await changed.result(), "notReady");
  assert.equal(await held.result(), "policyBlocked");
  assert.deepEqual(hub.starts, []);

  hub.cards[1].desc = "unserved/shop";
  const unserved = await hub.request("CF-22");
  await hub.tick();
  assert.equal(await unserved.result(), "projectUnavailable");
  assert.deepEqual(hub.starts, ["CF-21"]);
});

test("an expired request and another board's request do not change automatic order", async t => {
  const hub = await setup(t);
  const expired = await hub.request("CF-22", { expiresAt: Date.now() - 1 });
  const wrongBoard = await hub.request("CF-22", { socket: "/tmp/other-board.sock" });
  await hub.tick();
  await assert.rejects(readFile(expired.path), { code: "ENOENT" });
  assert.equal(await wrongBoard.result(), "projectUnavailable");
  assert.deepEqual(hub.starts, ["CF-21"]);
});

test("only reports success when the builder starts and the card moves", async t => {
  const hub = await setup(t);
  hub.options.startCard = async () => {};
  const unavailable = await hub.request("CF-21");
  await hub.tick();
  assert.equal(await unavailable.result(), "startFailed");
});

test("requires the known scheduling loop and applies once", () => {
  assert.throws(() => patchEngine(fixture.replace("const dry", "const dryRun")), /Expected one known dispatcher startup/);
  assert.throws(() => patchEngine(fixture.replace("for (const c of ready)", "for (const c of [])")), /Expected one known Ready scheduling loop/);
  const patched = patchEngine(fixture);
  assert.equal(patchEngine(patched), patched);
});
