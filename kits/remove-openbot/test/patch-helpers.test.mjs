// Tests for patch-helpers.mjs, run against a copy of fixtures/scripts in a temporary folder.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, existsSync, mkdtempSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const KIT = dirname(dirname(fileURLToPath(import.meta.url)));
const FIXTURE = join(KIT, "fixtures", "scripts");
const PATCH = join(KIT, "patch-helpers.mjs");
const FILES = ["slot-run.sh", "graphify-card.sh", "slots.conf"];

function copyFixture() {
  const dir = mkdtempSync(join(tmpdir(), "cf helpers "));
  cpSync(FIXTURE, join(dir, "scripts"), { recursive: true });
  return { scripts: join(dir, "scripts"), bin: join(dir, "bin") };
}

const patch = (verb, scripts, bin) => spawnSync(process.execPath, [PATCH, verb, scripts, bin], { encoding: "utf8" });
// A nested node --test reports to its parent when NODE_TEST_CONTEXT is set, so it is dropped.
function childEnv(bin) {
  const { NODE_TEST_CONTEXT, ...env } = process.env;
  return { ...env, CF_HELPERS_BIN: bin };
}

const lines = (p) => readFileSync(p, "utf8").split("\n");

function snapshot(dir) {
  const out = {};
  for (const f of readdirSync(dir)) out[f] = { bytes: readFileSync(join(dir, f)).toString("base64"), mtime: statSync(join(dir, f)).mtimeMs };
  return out;
}

test("check names a missing anchor and writes nothing", () => {
  const { scripts, bin } = copyFixture();
  const p = join(scripts, "graphify-card.sh");
  writeFileSync(p, readFileSync(p, "utf8").replace(`cfg="$HOME/OpenBot/scripts/dispatcher/config.json"`, `cfg="$HOME/elsewhere/config.json"`));
  const before = snapshot(scripts);
  const r = patch("check", scripts, bin);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /graphify-card\.sh: missing: cfg="\$HOME\/OpenBot\/scripts\/dispatcher\/config\.json"/);
  assert.deepEqual(snapshot(scripts), before);
  assert.ok(!existsSync(bin), "check created the bin folder");

  const a = patch("apply", scripts, bin);
  assert.equal(a.status, 1);
  assert.ok(!existsSync(bin), "apply wrote with an anchor missing");
});

test("check passes on the fixtures and writes nothing", () => {
  const { scripts, bin } = copyFixture();
  const before = snapshot(scripts);
  const r = patch("check", scripts, bin);
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(snapshot(scripts), before);
  assert.ok(!existsSync(bin));
});

test("a doubled anchor is refused", () => {
  const { scripts, bin } = copyFixture();
  const p = join(scripts, "slot-run.sh");
  writeFileSync(p, readFileSync(p, "utf8") + `BASE="\${HOME}/.openbot-slots"\n`);
  const r = patch("check", scripts, bin);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /slot-run\.sh: found 2 times, expected 1: BASE=/);
});

test("patched helpers name no OpenBot and keep SLOTS", () => {
  const { scripts, bin } = copyFixture();
  const r = patch("apply", scripts, bin);
  assert.equal(r.status, 0, r.stderr);
  for (const f of FILES) {
    assert.ok(existsSync(join(bin, f)), `${f} missing`);
    assert.doesNotMatch(readFileSync(join(bin, f), "utf8"), /openbot/i, `${f} still names OpenBot`);
  }
  for (const f of ["slot-run.sh", "graphify-card.sh"]) {
    assert.equal(statSync(join(bin, f)).mode & 0o777, 0o755);
    const n = spawnSync("bash", ["-n", join(bin, f)], { encoding: "utf8" });
    assert.equal(n.status, 0, n.stderr);
  }
  const slots = (p) => lines(p).filter((l) => l.startsWith("SLOTS="));
  assert.deepEqual(slots(join(bin, "slots.conf")), slots(join(scripts, "slots.conf")));
  assert.equal(lines(join(bin, "slots.conf"))[0], "# Cherry Flow slot cap: one line SLOTS=<n>, set from measurement");
  assert.ok(!readdirSync(bin).some((f) => !FILES.includes(f)), "temp files left in bin");
});

test("F1 a CONF line with more after the closing quote is refused", () => {
  const { scripts, bin } = copyFixture();
  const p = join(scripts, "slot-run.sh");
  writeFileSync(p, readFileSync(p, "utf8").replace(`CONF="\${HOME}/OpenBot/scripts/slots.conf"`, `CONF="\${HOME}/OpenBot/scripts/slots.conf".local`));
  const r = patch("check", scripts, bin);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /slot-run\.sh: missing: CONF=/);
});

test("F2 F3 SLOTS= with a trailing comment is kept, an indented OpenBot comment is replaced", () => {
  const { scripts, bin } = copyFixture();
  writeFileSync(join(scripts, "slots.conf"), "\t  # see OpEnBoT notes\nSLOTS=2  # count from measurement\n");
  const r = patch("apply", scripts, bin);
  assert.equal(r.status, 0, r.stderr);
  assert.equal(readFileSync(join(bin, "slots.conf"), "utf8"),
    "# Cherry Flow slot cap: one line SLOTS=<n>, set from measurement\nSLOTS=2  # count from measurement\n");
});

test("F4 bytes outside the anchors are kept as they are", () => {
  const { scripts, bin } = copyFixture();
  const p = join(scripts, "graphify-card.sh");
  const odd = Buffer.from([0x23, 0x20, 0xa9, 0x0a]);
  writeFileSync(p, Buffer.concat([readFileSync(p), odd]));
  assert.equal(patch("apply", scripts, bin).status, 0);
  const out = readFileSync(join(bin, "graphify-card.sh"));
  assert.ok(out.subarray(out.length - odd.length).equals(odd), "the 0xA9 byte changed");
});

test("only the anchor lines change", () => {
  const { scripts, bin } = copyFixture();
  assert.equal(patch("apply", scripts, bin).status, 0);
  const changed = (f) => {
    const a = lines(join(scripts, f)), b = lines(join(bin, f));
    assert.equal(a.length, b.length, `${f} line count changed`);
    return a.flatMap((l, i) => (l === b[i] ? [] : [[l, b[i]]]));
  };
  const H = "Library/Application Support/Cherry Flow";
  assert.deepEqual(changed("slot-run.sh"), [
    ["# Usage: ~/OpenBot/scripts/slot-run.sh <command> [args...]", `# Usage: "$HOME/${H}/dispatcher/bin/slot-run.sh" <command> [args...]`],
    ["#   e.g. ~/OpenBot/scripts/slot-run.sh mvn -o verify", `#   e.g. "$HOME/${H}/dispatcher/bin/slot-run.sh" mvn -o verify`],
    ["# Status: ~/OpenBot/scripts/slot-run.sh --status", `# Status: "$HOME/${H}/dispatcher/bin/slot-run.sh" --status`],
    [`BASE="\${HOME}/.openbot-slots"`, `BASE="\${HOME}/${H}/slots"`],
    [`CONF="\${HOME}/OpenBot/scripts/slots.conf"   # one line: SLOTS=<n>, set from measurement`,
      `CONF="\${HOME}/${H}/dispatcher/bin/slots.conf"   # one line: SLOTS=<n>, set from measurement`],
  ]);
  assert.deepEqual(changed("graphify-card.sh"), [
    [`cfg="$HOME/OpenBot/scripts/dispatcher/config.json"`, `cfg="$HOME/${H}/dispatcher/config.json"`],
  ]);
});

test("dispatcher-test/slot-run.test.mjs passes against the patched helpers (B5–B7)", { timeout: 120_000 }, () => {
  const { scripts, bin } = copyFixture();
  assert.equal(patch("apply", scripts, bin).status, 0);
  const r = spawnSync(process.execPath, ["--test", "--test-reporter=tap", join(KIT, "dispatcher-test", "slot-run.test.mjs")], {
    encoding: "utf8", env: childEnv(bin) });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /# pass 3/);
});

test("slot-run.test.mjs fails against the unpatched helpers", { timeout: 120_000 }, () => {
  const { scripts } = copyFixture();
  const r = spawnSync(process.execPath, ["--test", "--test-reporter=tap", join(KIT, "dispatcher-test", "slot-run.test.mjs")], {
    encoding: "utf8", env: childEnv(scripts) });
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /# fail 3/);
});
