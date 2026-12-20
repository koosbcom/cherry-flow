// B5–B7: the helpers in bin/ run under real bash with HOME in a temp folder whose path has a space.
// Installed in <NEWD>/test/, it reads <NEWD>/bin; CF_HELPERS_BIN points it at another bin folder (the kit's tests use it).
// Each test copies the helpers into <tmp HOME>/Library/Application Support/Cherry Flow/dispatcher/bin, as the dispatcher lays them out.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const BIN = process.env.CF_HELPERS_BIN || join(dirname(dirname(fileURLToPath(import.meta.url))), "bin");

function home() {
  const h = mkdtempSync(join(tmpdir(), "cf home "));
  const bin = join(h, "Library", "Application Support", "Cherry Flow", "dispatcher", "bin");
  mkdirSync(bin, { recursive: true });
  for (const f of ["slot-run.sh", "graphify-card.sh"]) copyFileSync(join(BIN, f), join(bin, f));
  return { h, bin };
}

const envOf = (h, extra = {}) => ({ ...process.env, HOME: h, SLOT_OWNER: "test", ...extra });

function run(file, args, env) {
  return new Promise((resolve) => {
    const p = spawn("bash", [file, ...args], { env });
    let out = "";
    p.stdout.on("data", (d) => { out += d; });
    p.stderr.on("data", (d) => { out += d; });
    p.on("close", (code) => resolve({ code, out, at: Date.now() }));
  });
}

async function until(pred, ms, what) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (pred()) return;
    await new Promise((r) => setTimeout(r, 100));
  }
  assert.fail(`timed out waiting for ${what}`);
}

test("B5 slot-run keeps its locks in Cherry Flow's slots folder", () => {
  const { h, bin } = home();
  const r = spawnSync("bash", [join(bin, "slot-run.sh"), "true"], { env: envOf(h), encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
  assert.ok(existsSync(join(h, "Library", "Application Support", "Cherry Flow", "slots")), "slots folder missing");
  assert.ok(!existsSync(join(h, ".openbot-slots")), "locks went to ~/.openbot-slots");
});

test("B6 a run through a symlink shares the one cap", { timeout: 60_000 }, async () => {
  const { h, bin } = home();
  writeFileSync(join(bin, "slots.conf"), "SLOTS=1\n");
  const old = join(h, "OpenBot", "scripts");
  mkdirSync(old, { recursive: true });
  symlinkSync(join(bin, "slot-run.sh"), join(old, "slot-run.sh"));
  const status = () => spawnSync("bash", [join(bin, "slot-run.sh"), "--status"], { env: envOf(h), encoding: "utf8" }).stdout;

  const a = run(join(old, "slot-run.sh"), ["sleep", "3"], envOf(h, { SLOT_OWNER: "A" }));
  await until(() => /^slot 1: A /m.test(status()), 10_000, "run A to take slot 1");
  const b = run(join(bin, "slot-run.sh"), ["true"], envOf(h, { SLOT_OWNER: "B" }));
  await until(() => /^waiting: 1$/m.test(status()), 10_000, "run B to queue");
  const s = status();
  assert.match(s, /^slot 1: A /m);
  assert.doesNotMatch(s, /^slot 2:/m, "SLOTS=1 was not read");

  const [ra, rb] = await Promise.all([a, b]);
  assert.equal(ra.code, 0, ra.out);
  assert.equal(rb.code, 0, rb.out);
  assert.ok(rb.at > ra.at, "B finished before A");
});

test("B7 graphify-card.sh reads Cherry Flow's config.json", () => {
  const { h, bin } = home();
  writeFileSync(join(dirname(bin), "config.json"), JSON.stringify({ graphify: { version: "9.9.9" } }));
  // PATH with node and the system tools only, so graphify is missing.
  const tools = join(h, "tools");
  mkdirSync(tools);
  symlinkSync(process.execPath, join(tools, "node"));
  const r = spawnSync("bash", [join(bin, "graphify-card.sh"), h], {
    env: envOf(h, { PATH: `${tools}:/usr/bin:/bin`, GRAPHIFY_PIN: "" }), encoding: "utf8" });
  assert.equal(r.status, 3, r.stdout + r.stderr);
  // The helper prints its graphify messages on stdout; both streams are read.
  assert.match(r.stdout + r.stderr, /9\.9\.9/);
});
