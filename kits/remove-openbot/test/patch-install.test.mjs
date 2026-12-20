// Tests for patch-install.mjs and repoint-remove-t3.sh, run on copies of the invented fixtures in a
// temporary HOME. launchctl is test/fake-launchctl.sh; nothing outside the temp folder changes.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const KIT = dirname(dirname(fileURLToPath(import.meta.url)));
const FIXTURE = join(KIT, "fixtures", "dispatcher");
const SPECS = join(KIT, "fixtures", "remove-t3");
const PATCH = join(KIT, "patch-install.mjs");
const REPOINT = join(KIT, "repoint-remove-t3.sh");
const FAKE_LC = join(KIT, "test", "fake-launchctl.sh");
const OLD = "com.__USER__.openbot-dispatcher";
const NEW = "com.__USER__.cherry-flow-dispatcher";
const NEWD_SHELL = `"$HOME/Library/Application Support/Cherry Flow/dispatcher`;
const UID = process.getuid();

// A temp HOME holding the fixture at Cherry Flow's dispatcher folder, a fake launchctl on PATH and its state folder.
function home(name = "cf486-kit-") {
  const h = mkdtempSync(join(tmpdir(), name));
  const dir = join(h, "Library", "Application Support", "Cherry Flow", "dispatcher");
  mkdirSync(dirname(dir), { recursive: true });
  cpSync(FIXTURE, dir, { recursive: true });
  // config.json belongs to another card's fixture; install.sh live only flips dryRun in it.
  if (!existsSync(join(dir, "config.json"))) writeFileSync(join(dir, "config.json"), JSON.stringify({ dryRun: true }));
  mkdirSync(join(h, "Library", "LaunchAgents"), { recursive: true });
  const bin = join(h, "bin");
  mkdirSync(bin);
  symlinkSync(FAKE_LC, join(bin, "launchctl"));
  const lc = join(h, "lc");
  mkdirSync(lc);
  return { h, dir, bin, lc };
}

const patch = (verb, dir, extra = []) =>
  spawnSync(process.execPath, [PATCH, verb, dir, "--label", NEW, "--old-label", OLD, ...extra], { encoding: "utf8" });

function patched(name) {
  const t = home(name);
  const r = patch("apply", t.dir);
  assert.equal(r.status, 0, r.stderr);
  return t;
}

function install(t, verb, env = {}) {
  return spawnSync("bash", [join(t.dir, "install.sh"), verb], { encoding: "utf8", cwd: t.h,
    env: { ...process.env, HOME: t.h, PATH: `${t.bin}:${process.env.PATH}`, FAKE_LC_DIR: t.lc, ...env } });
}

const lcLog = (t) => (existsSync(join(t.lc, "log")) ? readFileSync(join(t.lc, "log"), "utf8").trim().split("\n") : []);
const loadNew = (t) => writeFileSync(join(t.lc, NEW), "");

function snapshot(dir) {
  const out = {};
  const walk = (d) => {
    for (const name of readdirSync(d)) {
      const p = join(d, name);
      const st = statSync(p);
      if (st.isDirectory()) walk(p);
      else out[relative(dir, p)] = { bytes: readFileSync(p).toString("base64"), mtime: st.mtimeMs };
    }
  };
  walk(dir);
  return out;
}

const plist = (file) => JSON.parse(spawnSync("plutil", ["-convert", "json", "-o", "-", file], { encoding: "utf8" }).stdout);

test("install live waits for the old label before bootstrap", () => {
  const t = patched();
  loadNew(t);
  const started = Date.now();
  const r = install(t, "live", { FAKE_LC_LINGER: "3" });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.ok(Date.now() - started >= 2000, "live returned before the label could be gone");
  const log = lcLog(t);
  const at = (re) => log.findIndex((l) => re.test(l));
  const boot = at(/^bootstrap /);
  const enable = at(/^enable /);
  const gone = at(/^print .* -> 113$/);
  assert.ok(log.includes(`bootout gui/${UID}/${NEW} -> 0`), log.join("\n") + r.stdout + r.stderr);
  assert.ok(log.some((l) => l.startsWith(`print gui/${UID}/${NEW}`) && l.endsWith("-> 0")), "never saw the label linger");
  assert.ok(gone >= 0 && gone < boot, log.join("\n"));
  assert.ok(enable >= 0 && enable < boot, log.join("\n"));
  assert.equal(log[enable], `enable gui/${UID}/${NEW} -> 0`);
  assert.ok(log[boot].endsWith(`${NEW}.plist -> 0`), log[boot]);
  assert.ok(!log.some((l) => l.includes("openbot")), log.join("\n"));
});

test("install live on a first install, with no job loaded, still bootstraps", () => {
  const t = patched();
  const r = install(t, "live");
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.ok(lcLog(t).some((l) => l.startsWith("bootstrap ") && l.endsWith("-> 0")), lcLog(t).join("\n"));
});

test("the rendered plist keeps every key and moves the paths", () => {
  const t = patched();
  assert.ok(!existsSync(join(t.dir, `${OLD}.plist`)), "apply leaves the old template");
  const template = readFileSync(join(t.dir, `${NEW}.plist`), "utf8");
  assert.ok(template.includes("<string>__DIR__/dispatcher.mjs</string>"), template);
  assert.ok(!/\/Users\/|OpenBot/i.test(template), template);
  assert.equal(install(t, "live").status, 0);
  const rendered = join(t.h, "Library", "LaunchAgents", `${NEW}.plist`);
  assert.equal(spawnSync("plutil", ["-lint", rendered]).status, 0);
  const now = plist(rendered);
  // The old template rendered the way the old install.sh did, for the keys that must not change.
  const oldFile = join(t.h, "old.plist");
  writeFileSync(oldFile, readFileSync(join(FIXTURE, `${OLD}.plist`), "utf8")
    .replace("__NODE__", now.ProgramArguments[0]).replace("__PATH__", now.EnvironmentVariables.PATH));
  const was = plist(oldFile);
  assert.equal(now.Label, NEW);
  assert.equal(now.ProgramArguments[1], `${t.dir}/dispatcher.mjs`);
  assert.equal(now.WorkingDirectory, t.dir);
  assert.equal(now.StandardOutPath, `${t.dir}/dispatcher.out.log`);
  assert.equal(now.StandardErrorPath, `${t.dir}/dispatcher.err.log`);
  const rest = (p) => { const { Label, ProgramArguments, WorkingDirectory, StandardOutPath, StandardErrorPath, ...o } = p; return { ...o, args: ProgramArguments.length, node: ProgramArguments[0] }; };
  assert.deepEqual(rest(now), rest(was));
  assert.deepEqual(Object.keys(now).sort(), Object.keys(was).sort());
  assert.deepEqual(Object.keys(now.EnvironmentVariables), ["PATH"]);
});

test("stop boots out by label", () => {
  const t = patched();
  loadNew(t);
  const r = install(t, "stop", { FAKE_LC_LINGER: "2" });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  const log = lcLog(t);
  assert.equal(log[0], `bootout gui/${UID}/${NEW} -> 0`);
  assert.ok(log.at(-1).startsWith(`print gui/${UID}/${NEW}`) && log.at(-1).endsWith("-> 113"), log.join("\n"));
  assert.ok(!log.some((l) => l.startsWith("disable") || l.includes("openbot")), log.join("\n"));
});

test("stop fails when the label is still there at the time limit", () => {
  const t = patched();
  loadNew(t);
  const r = install(t, "stop", { FAKE_LC_LINGER: "60", CF_DISPATCHER_WAIT_S: "2" });
  assert.notEqual(r.status, 0, r.stdout);
  assert.ok(!r.stdout.includes("stopped"), r.stdout);
});

test("README and dispatcher.mjs name Cherry Flow", () => {
  const t = patched();
  const readme = readFileSync(join(t.dir, "README.md"), "utf8");
  assert.equal(readme.split("\n")[0], "# Cherry Flow dispatcher");
  assert.ok(readme.includes(`\`bash ${NEWD_SHELL}/install.sh" check | dry | live | stop\``), readme);
  assert.ok(!/openbot/i.test(readme), readme);
  const before = readFileSync(join(FIXTURE, "dispatcher.mjs"), "utf8").split("\n");
  const after = readFileSync(join(t.dir, "dispatcher.mjs"), "utf8").split("\n");
  assert.ok(after[1].startsWith("// Cherry Flow dispatcher: moves Agents Workflow cards"), after[1]);
  assert.deepEqual([...after.slice(0, 1), ...after.slice(2)], [...before.slice(0, 1), ...before.slice(2)]);
});

test("install.sh names no OpenBot outside the Keychain loop", () => {
  const t = patched();
  const file = join(t.dir, "install.sh");
  assert.equal(spawnSync("bash", ["-n", file]).status, 0);
  const lines = readFileSync(file, "utf8").split("\n");
  assert.equal(lines[1], `# Run on the Mac: bash ${NEWD_SHELL}/install.sh" [check|dry|live|stop]`);
  assert.ok(lines.includes(`D=${NEWD_SHELL}"; cd "$D"`), lines.join("\n"));
  const hits = lines.filter((l) => /openbot/i.test(l));
  assert.deepEqual(hits, [`    security find-generic-password -s openbot-dispatcher -a "$a" >/dev/null 2>&1 && echo "  $a ok" || echo "  $a MISSING"; done`]);
  assert.ok(!lines.some((l) => /launchctl (load|unload)\b/.test(l)));
  // check and dry stay as they were.
  const old = readFileSync(join(FIXTURE, "install.sh"), "utf8");
  const block = (text, from, to) => text.slice(text.indexOf(from), text.indexOf(to));
  assert.equal(block(lines.join("\n"), "check() {", "case \"$step\""), block(old, "check() {", "case \"$step\""));
  assert.equal(block(lines.join("\n"), "  check) check ;;", "  live)"), block(old, "  check) check ;;", "  live)"));
});

test("check writes nothing and names each missing anchor", () => {
  const t = home();
  const before = snapshot(t.dir);
  assert.equal(patch("check", t.dir).status, 0);
  assert.deepEqual(snapshot(t.dir), before);
  writeFileSync(join(t.dir, "install.sh"), readFileSync(join(t.dir, "install.sh"), "utf8").replace(/^PL=.*$/m, "PL=elsewhere"));
  const r = patch("apply", t.dir);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /^install\.sh I3 missing: PL=/m);
  assert.equal(readFileSync(join(t.dir, "README.md"), "utf8"), readFileSync(join(FIXTURE, "README.md"), "utf8"), "a failed apply wrote README.md");
});

test("apply twice refuses: already patched", () => {
  const t = patched();
  const r = patch("apply", t.dir);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /already patched/);
});

test("remove-t3 specs point at the new folder", () => {
  const dir = mkdtempSync(join(tmpdir(), "remove-t3-specs-"));
  cpSync(SPECS, dir, { recursive: true });
  const r = spawnSync("bash", [REPOINT, dir], { encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
  const grep = spawnSync("grep", ["-n", "OpenBot/scripts/dispatcher\\|openbot-dispatcher", join(dir, "B-dispatcher.md"), join(dir, "C-openbot-cutover-uninstall.md")], { encoding: "utf8" });
  const hits = grep.stdout.trim().split("\n").filter(Boolean);
  assert.ok(hits.length > 0 && hits.every((l) => /^[^:]+:\d+:> history:/.test(l)), hits.join("\n"));
  const b = readFileSync(join(dir, "B-dispatcher.md"), "utf8");
  const c = readFileSync(join(dir, "C-openbot-cutover-uninstall.md"), "utf8");
  assert.ok(b.includes("`com.__USER__.cherry-flow-dispatcher`"), b);
  assert.ok(b.includes(`\`cp -R ${NEWD_SHELL}" "$TMPDIR/dsp"`), b);
  assert.ok(b.includes(`${NEWD_SHELL}/bin/slot-run.sh" <command>`), b);
  assert.ok(c.includes(`${NEWD_SHELL}/bin/slot-run.sh" --status`), c);
  assert.ok(c.includes("`~/Library/Application Support/Cherry Flow/dispatcher/bin/slot-run.sh` (the run cap)"), c);
  assert.ok(!/(^|[^\w/])scripts\/slot-run\.sh/m.test(c.split("\n").filter((l) => !l.startsWith("> history:")).join("\n")), c);
  const step = (n) => c.split("\n").find((l) => l.startsWith(`${n}. `));
  assert.ok(step(7).includes(`\`bash ${NEWD_SHELL}/install.sh" stop\``), step(7));
  assert.ok(step(13).includes(`\`bash ${NEWD_SHELL}/install.sh" live\``), step(13));
  assert.ok(c.includes("> history: step 7 used to read `bash ~/OpenBot/scripts/dispatcher/install.sh stop`."));
  // A second run changes nothing.
  const again = snapshot(dir);
  assert.equal(spawnSync("bash", [REPOINT, dir]).status, 0);
  assert.deepEqual(Object.fromEntries(Object.entries(snapshot(dir)).map(([k, v]) => [k, v.bytes])),
    Object.fromEntries(Object.entries(again).map(([k, v]) => [k, v.bytes])));
});

test("the dispatcher stand-in ticks and reads the Keychain only for Trello", () => {
  for (const kind of ["cherry", "trello", undefined]) {
    const t = home();
    // dryRun on: the stand-in still writes state.json on every tick.
    writeFileSync(join(t.dir, "config.json"), JSON.stringify({ dryRun: true, ...(kind ? { store: { kind } } : {}), keychain: { service: "example-service" } }));
    writeFileSync(join(t.bin, "security"), `#!/usr/bin/env bash\necho "$*" >> "${t.lc}/security"\nexit 44\n`, { mode: 0o755 });
    const r = spawnSync(process.execPath, [join(t.dir, "dispatcher.mjs"), "--once"], { encoding: "utf8",
      env: { ...process.env, HOME: t.h, PATH: `${t.bin}:${process.env.PATH}` } });
    assert.equal(r.status, 0, r.stderr);
    const state = JSON.parse(readFileSync(join(t.dir, "state.json"), "utf8"));
    assert.deepEqual(Object.keys(state.cards), ["EX-101", "EX-102"]);
    assert.equal(typeof state.lastTick, "number");
    assert.ok(!readdirSync(t.dir).some((n) => n.includes(".tmp-")));
    assert.match(readFileSync(join(t.dir, "events.jsonl"), "utf8"), /^\{"at":"\d{4}-.*"kind":"tick"/m);
    assert.match(readFileSync(join(t.dir, "dispatcher.lock"), "utf8"), /^\d+$/);
    assert.equal(existsSync(join(t.lc, "security")), kind === "trello", kind);
  }
});

test("a folder with & and # in its path reaches the plist exactly", () => {
  const t = patched("cf486 a&b #c ");
  const r = install(t, "live");
  assert.equal(r.status, 0, r.stdout + r.stderr);
  const rendered = join(t.h, "Library", "LaunchAgents", `${NEW}.plist`);
  assert.equal(spawnSync("plutil", ["-lint", rendered]).status, 0, readFileSync(rendered, "utf8"));
  const now = plist(rendered);
  assert.equal(now.ProgramArguments[1], `${t.dir}/dispatcher.mjs`);
  assert.equal(now.WorkingDirectory, t.dir);
  assert.equal(now.StandardErrorPath, `${t.dir}/dispatcher.err.log`);
});

test("live stops before enable when the job does not go, even without errexit", () => {
  const t = home();
  const file = join(t.dir, "install.sh");
  writeFileSync(file, readFileSync(file, "utf8").replace("set -euo pipefail", "set -uo pipefail"));
  assert.equal(patch("apply", t.dir).status, 0);
  loadNew(t);
  const r = install(t, "live", { FAKE_LC_BOOTOUT_RC: "5" });
  assert.notEqual(r.status, 0, r.stdout);
  const log = lcLog(t);
  assert.ok(!log.some((l) => /^(enable|bootstrap) /.test(l)), log.join("\n"));
  assert.ok(!r.stdout.includes("dispatcher running"), r.stdout);
});

test("the wait counts elapsed time, print included, and the script caps it at 90 s", () => {
  const t = patched();
  loadNew(t);
  const started = Date.now();
  const r = install(t, "stop", { FAKE_LC_LINGER: "60", FAKE_LC_PRINT_DELAY: "1", CF_DISPATCHER_WAIT_S: "3" });
  assert.notEqual(r.status, 0);
  assert.ok(Date.now() - started < 5500, `took ${Date.now() - started} ms`);
  const text = readFileSync(join(t.dir, "install.sh"), "utf8");
  assert.ok(text.includes(`[[ "$WAIT_S" =~ ^[0-9]+$ ]] && (( WAIT_S <= 90 )) || WAIT_S=90`), text);
  const clamp = spawnSync("bash", ["-c", `WAIT_S=92; [[ "$WAIT_S" =~ ^[0-9]+$ ]] && (( WAIT_S <= 90 )) || WAIT_S=90; echo $WAIT_S`], { encoding: "utf8" });
  assert.equal(clamp.stdout.trim(), "90");
});

test("a failed apply puts every file back and the next apply finishes", () => {
  const t = home();
  const before = snapshot(t.dir);
  mkdirSync(join(t.dir, "README.md.cf486-tmp"));
  const r = patch("apply", t.dir);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /^apply failed, every file put back/m);
  rmSync(join(t.dir, "README.md.cf486-tmp"), { recursive: true });
  const after = snapshot(t.dir);
  for (const k of Object.keys(before)) assert.equal(after[k]?.bytes, before[k].bytes, k);
  assert.deepEqual(Object.keys(after).sort(), Object.keys(before).sort());
  const again = patch("apply", t.dir);
  assert.equal(again.status, 0, again.stderr);
  assert.ok(existsSync(join(t.dir, `${NEW}.plist`)) && !existsSync(join(t.dir, `${OLD}.plist`)));
});

test("a print slower than the time left does not count, and live stops", () => {
  const t = patched();
  loadNew(t);
  const started = Date.now();
  // The label is gone at once, but print takes 3 s to say so: past a 1 s deadline.
  const r = install(t, "live", { FAKE_LC_PRINT_DELAY: "3", CF_DISPATCHER_WAIT_S: "1" });
  assert.notEqual(r.status, 0, r.stdout);
  assert.ok(Date.now() - started < 2500, `took ${Date.now() - started} ms`);
  assert.ok(!lcLog(t).some((l) => /^(enable|bootstrap) /.test(l)), lcLog(t).join("\n"));
});

test("a failed apply restores read-only files and an existing target template by rename", () => {
  const t = home();
  const readme = join(t.dir, "README.md");
  chmodSync(readme, 0o444);
  writeFileSync(join(t.dir, `${NEW}.plist`), "left from before\n");
  const before = snapshot(t.dir);
  mkdirSync(join(t.dir, "dispatcher.mjs.cf486-tmp")); // fails after README.md was replaced
  const r = patch("apply", t.dir);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /^apply failed, every file put back/m);
  assert.ok(!/could not put back/.test(r.stderr), r.stderr);
  rmSync(join(t.dir, "dispatcher.mjs.cf486-tmp"), { recursive: true });
  const after = snapshot(t.dir);
  assert.deepEqual(Object.keys(after).sort(), Object.keys(before).sort());
  for (const k of Object.keys(before)) assert.equal(after[k].bytes, before[k].bytes, k);
  assert.equal(statSync(readme).mode & 0o777, 0o444);
  const again = patch("apply", t.dir);
  assert.equal(again.status, 0, again.stderr);
  assert.equal(readFileSync(readme, "utf8").split("\n")[0], "# Cherry Flow dispatcher");
  assert.ok(!readdirSync(t.dir).some((n) => n.endsWith(".cf486-orig")));
});

test("stop ends within CF_DISPATCHER_WAIT_S of wall-clock time when the label never goes", () => {
  const t = patched();
  loadNew(t);
  const started = Date.now();
  const r = install(t, "stop", { FAKE_LC_LINGER: "600", FAKE_LC_PRINT_DELAY: "0.5", CF_DISPATCHER_WAIT_S: "3" });
  const took = Date.now() - started;
  assert.notEqual(r.status, 0, r.stdout);
  assert.ok(took <= 3000, `took ${took} ms`);
});

test("check and apply on a folder that does not exist fail cleanly", () => {
  const missing = join(tmpdir(), `cf486-missing-${process.pid}-${Date.now()}`);
  for (const verb of ["check", "apply"]) {
    const r = patch(verb, missing);
    assert.equal(r.status, 1, verb);
    const lines = r.stderr.trim().split("\n");
    assert.deepEqual(lines, [`${missing} is not a directory`], r.stderr);
    assert.ok(!/^\s*at /m.test(r.stderr), r.stderr);
  }
});

test("a one-second wait still runs the first print, and stop succeeds when the job is already gone", () => {
  for (const loaded of [true, false]) {
    const t = patched();
    if (loaded) loadNew(t);
    const r = install(t, "stop", { CF_DISPATCHER_WAIT_S: "1" });
    assert.equal(r.status, 0, r.stdout + r.stderr);
    assert.ok(lcLog(t).some((l) => l.startsWith(`print gui/${UID}/${NEW}`) && l.endsWith("-> 113")), lcLog(t).join("\n"));
  }
});

test("a wait value outside 1 to 90 falls back to 90, a huge one included", () => {
  const t = patched();
  const text = readFileSync(join(t.dir, "install.sh"), "utf8");
  const lines = text.split("\n").filter((l) => l.startsWith("WAIT_S=") || l.startsWith("[[ \"$WAIT_S\""));
  for (const [given, want] of [["9223372036854775808", "90"], ["92", "90"], ["0", "90"], ["08", "90"], ["-5", "90"], ["abc", "90"], ["1", "1"], ["90", "90"]]) {
    const r = spawnSync("bash", ["-c", `set -euo pipefail\n${lines.join("\n")}\necho $WAIT_S`], { encoding: "utf8", env: { ...process.env, CF_DISPATCHER_WAIT_S: given } });
    assert.equal(r.stdout.trim(), want, `${given}: ${r.stderr}`);
  }
});

test("a launchctl that ignores SIGTERM is still cut off at the deadline", () => {
  const t = patched();
  loadNew(t);
  const started = Date.now();
  const r = install(t, "stop", { FAKE_LC_LINGER: "600", FAKE_LC_PRINT_DELAY: "5", FAKE_LC_IGNORE_TERM: "1", CF_DISPATCHER_WAIT_S: "2" });
  const took = Date.now() - started;
  assert.notEqual(r.status, 0, r.stdout);
  assert.ok(took <= 2000, `took ${took} ms`);
  assert.match(r.stderr, /still loaded after 2 s/);
});
