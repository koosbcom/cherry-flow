import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { copyFile, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { test } from "node:test";
import { patchEngine } from "./patch-engine.mjs";

const fixture = `export async function tick({ state, cfg, trello, startCard, dry = false }) {
    const L = { ready: "Ready", building: "Building" };
    const cards = (await trello.lists())[0].cards;
    const ready = cards.filter(c => !state.cards[c.id]).map(c => ({ ...c, list: L.ready }));
    const businessOf = () => "orchard";
    const repoOf = (desc) => desc;
    const claimable = (_, repo) => repo === "orchard/shop";
    const active = () => Object.values(state.cards).length;
    const save = () => {};
    const log = () => {};
    for (const c of ready) {
      const b = businessOf(c.name);
      if (c.onHold) continue;
      if (active(b) >= (cfg.wip[b] ?? 0)) continue;
      try { await startCard(c); } catch (e) { log({ card: c.shortLink, error: \`start: \${e.message}\` }); }
      save();
    }
}`;

const socket = "/tmp/sample-board.sock";
const activity = "2026-12-01T10:00:00.123Z";

async function setup(t, wip = 1) {
  const root = await mkdtemp(join(tmpdir(), "ready-task-start-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const lib = join(root, "lib");
  const inbox = join(root, "start-requests");
  await mkdir(lib);
  await mkdir(inbox);
  const engine = join(lib, "engine.mjs");
  await writeFile(engine, patchEngine(fixture));
  await copyFile(new URL("./startRequests.mjs", import.meta.url), join(lib, "startRequests.mjs"));
  const { tick } = await import(pathToFileURL(engine));
  const cards = ["CF-21", "CF-22"].map(id => ({ id, shortLink: id, name: "[Orchard] Build checkout", desc: "orchard/shop", dateLastActivity: activity }));
  const starts = [];
  const options = {
    state: { cards: {} },
    cfg: { wip: { orchard: wip }, store: { kind: "cherry", socket } },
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
  return { tick: () => tick(options), request, cards, starts, options };
}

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
  assert.throws(() => patchEngine("different loop"), /Expected one known/);
  const patched = patchEngine(fixture);
  assert.equal(patchEngine(patched), patched);
});
