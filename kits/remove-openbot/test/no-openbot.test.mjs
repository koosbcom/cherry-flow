// Tests for dispatcher-test/no-openbot.test.mjs (B1):
// passes on the fixture patched by all three patchers, fails with file:line hits on the unpatched fixture,
// restricts the install.sh security exception to the Trello loop and exact service name,
// and requires the new plist template (following symlinks).
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, cpSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const KIT = dirname(dirname(fileURLToPath(import.meta.url)));
const FIXTURE_DSP = join(KIT, "fixtures", "dispatcher");
const FIXTURE_SCRIPTS = join(KIT, "fixtures", "scripts");
const B1_SRC = join(KIT, "dispatcher-test", "no-openbot.test.mjs");
const OLD_LABEL = "com.__USER__.openbot-dispatcher";
const NEW_LABEL = "com.__USER__.cherry-flow-dispatcher";

function childEnv() {
  const { NODE_TEST_CONTEXT, ...env } = process.env;
  return env;
}

function makeFixture(t) {
  const root = mkdtempSync(join(tmpdir(), "cf487 b1 "));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const dir = join(root, "dispatcher");
  const scripts = join(root, "scripts");
  cpSync(FIXTURE_DSP, dir, { recursive: true });
  cpSync(FIXTURE_SCRIPTS, scripts, { recursive: true });
  copyFileSync(B1_SRC, join(dir, "test", "no-openbot.test.mjs"));
  return { root, dir, scripts };
}

function runB1(dir) {
  return spawnSync(process.execPath, ["--test", "--test-reporter=tap", "test/no-openbot.test.mjs"], {
    cwd: dir,
    encoding: "utf8",
    env: childEnv(),
  });
}

function applyAllPatchers(dir, scripts) {
  const r1 = spawnSync(process.execPath, [join(KIT, "patch-dispatcher.mjs"), "apply", dir], { encoding: "utf8" });
  assert.equal(r1.status, 0, r1.stderr);
  const r2 = spawnSync(process.execPath, [join(KIT, "patch-helpers.mjs"), "apply", scripts, join(dir, "bin")], { encoding: "utf8" });
  assert.equal(r2.status, 0, r2.stderr);
  const r3 = spawnSync(
    process.execPath,
    [join(KIT, "patch-install.mjs"), "apply", dir, "--label", NEW_LABEL, "--old-label", OLD_LABEL],
    { encoding: "utf8" },
  );
  assert.equal(r3.status, 0, r3.stderr);
}

test("B1 passes on the fixture patched by all three patchers", (t) => {
  const { dir, scripts } = makeFixture(t);
  applyAllPatchers(dir, scripts);
  const r = runB1(dir);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /# pass 1/);
  assert.match(r.stdout, /# fail 0/);
});

test("B1 fails on the unpatched fixture and lists file:line hits", (t) => {
  const { dir } = makeFixture(t);
  const r = runB1(dir);
  assert.notEqual(r.status, 0, r.stdout);
  const out = r.stdout + r.stderr;
  for (const expected of [
    "dispatcher.mjs:2",
    "README.md:1",
    "install.sh:2",
    "install.sh:4",
    "config.json:39",
    "prompts/builder.md:16",
    `${OLD_LABEL}.plist:5`,
  ]) {
    assert.ok(out.includes(expected), `expected ${expected} in:\n${out}`);
  }
});

test("B1 enforces keychain allowlist only while config.json has keychain", (t) => {
  const { dir, scripts } = makeFixture(t);
  applyAllPatchers(dir, scripts);

  const cfgPath = join(dir, "config.json");
  const cfg = JSON.parse(readFileSync(cfgPath, "utf8"));
  delete cfg.keychain;
  writeFileSync(cfgPath, JSON.stringify(cfg, null, 2) + "\n");

  const failRes = runB1(dir);
  assert.notEqual(failRes.status, 0, failRes.stdout);
  assert.match(failRes.stdout + failRes.stderr, /install\.sh:\d+/);

  const installPath = join(dir, "install.sh");
  const cleaned = readFileSync(installPath, "utf8")
    .split("\n")
    .filter((l) => !l.includes("openbot-dispatcher"))
    .join("\n");
  writeFileSync(installPath, cleaned);

  const passRes = runB1(dir);
  assert.equal(passRes.status, 0, passRes.stdout + passRes.stderr);
});

test("B1 rejects security calls outside the Trello loop or with another service name (F5)", (t) => {
  const { dir, scripts } = makeFixture(t);
  applyAllPatchers(dir, scripts);

  const installPath = join(dir, "install.sh");
  const original = readFileSync(installPath, "utf8");

  // 1. security call outside the Trello keychain loop with exact service name.
  writeFileSync(installPath, original + '\nsecurity find-generic-password -s openbot-dispatcher -a extra >/dev/null 2>&1 || true\n');
  const rOutside = runB1(dir);
  assert.notEqual(rOutside.status, 0, rOutside.stdout);
  assert.match(rOutside.stdout + rOutside.stderr, /install\.sh:\d+/);

  // 2. security call inside the Trello loop with service prefix openbot-dispatcher-extra.
  writeFileSync(installPath, original.replace("-s openbot-dispatcher -a", "-s openbot-dispatcher-extra -a"));
  const rExtra = runB1(dir);
  assert.notEqual(rExtra.status, 0, rExtra.stdout);
  assert.match(rExtra.stdout + rExtra.stderr, /install\.sh:\d+/);
});

test("B1 requires the new plist template and scans symlinked plists (F6)", (t) => {
  const { root, dir, scripts } = makeFixture(t);
  applyAllPatchers(dir, scripts);
  const plistPath = join(dir, `${NEW_LABEL}.plist`);

  // 1. Missing plist fails B1.
  rmSync(plistPath);
  const rMissing = runB1(dir);
  assert.notEqual(rMissing.status, 0, rMissing.stdout);
  assert.match(rMissing.stdout + rMissing.stderr, /missing expected plist template/);

  // 2. Symlinked plist pointing to a file with OpenBot fails B1 with file:line.
  const outside = join(root, "rogue.plist");
  writeFileSync(outside, "<plist>\n  <string>~/OpenBot/scripts/dispatcher</string>\n</plist>\n");
  symlinkSync(outside, plistPath);
  const rSymlink = runB1(dir);
  assert.notEqual(rSymlink.status, 0, rSymlink.stdout);
  assert.match(rSymlink.stdout + rSymlink.stderr, new RegExp(`${NEW_LABEL}\\.plist:2`));

  // 3. Broken symlink plist fails B1.
  rmSync(outside);
  const rBroken = runB1(dir);
  assert.notEqual(rBroken.status, 0, rBroken.stdout);
  assert.match(rBroken.stdout + rBroken.stderr, /broken symlink/);
});

test("B1 scans card-tokens.mjs and bin/** when present", (t) => {
  const { dir, scripts } = makeFixture(t);
  applyAllPatchers(dir, scripts);
  writeFileSync(join(dir, "card-tokens.mjs"), "// uses ~/OpenBot/scripts/tokens\n");
  const r = runB1(dir);
  assert.notEqual(r.status, 0, r.stdout);
  assert.match(r.stdout + r.stderr, /card-tokens\.mjs:1/);
});

test("B1 rejects security calls after done or before for on the same line (F5)", (t) => {
  const { dir, scripts } = makeFixture(t);
  applyAllPatchers(dir, scripts);

  const installPath = join(dir, "install.sh");
  const original = readFileSync(installPath, "utf8");

  // 1. security call placed AFTER done on the same line.
  writeFileSync(
    installPath,
    original.replace(
      '|| echo "  $a MISSING"; done',
      '|| echo "  $a MISSING"; done; security find-generic-password -s openbot-dispatcher -a "$a" >/dev/null 2>&1 || true',
    ),
  );
  const rAfterDone = runB1(dir);
  assert.notEqual(rAfterDone.status, 0, rAfterDone.stdout);
  assert.match(rAfterDone.stdout + rAfterDone.stderr, /install\.sh:\d+/);

  // 2. security call placed BEFORE the Trello for loop on the same line.
  writeFileSync(
    installPath,
    original.replace(
      'echo "== keychain:"; for a in trello-key trello-token; do',
      'security find-generic-password -s openbot-dispatcher -a x >/dev/null 2>&1; for a in trello-key trello-token; do',
    ),
  );
  const rBeforeFor = runB1(dir);
  assert.notEqual(rBeforeFor.status, 0, rBeforeFor.stdout);
  assert.match(rBeforeFor.stdout + rBeforeFor.stderr, /install\.sh:\d+/);
});

test("B1 requires the exact plist derived from install.sh LABEL (F6)", (t) => {
  const { dir, scripts } = makeFixture(t);
  applyAllPatchers(dir, scripts);
  const plistPath = join(dir, `${NEW_LABEL}.plist`);
  const wrongUserPlist = join(dir, "com.otheruser.cherry-flow-dispatcher.plist");
  writeFileSync(wrongUserPlist, readFileSync(plistPath, "utf8"));
  rmSync(plistPath);

  const r = runB1(dir);
  assert.notEqual(r.status, 0, r.stdout);
  assert.match(r.stdout + r.stderr, new RegExp(`missing expected plist template \\(${NEW_LABEL}\\.plist\\)`));
});
