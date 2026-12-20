// Unit tests for test/fake-bin/launchctl, test/fake-bin/stat, and test/mock-lib.sh ownership/safety.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const KIT = dirname(dirname(fileURLToPath(import.meta.url)));

function runBash(body, extraEnv = {}) {
  return spawnSync("bash", ["-euo", "pipefail", "-c", `KIT=${JSON.stringify(KIT)}\nsource "$KIT/test/mock-lib.sh"\n${body}`], {
    encoding: "utf8",
    env: { ...process.env, ...extraEnv },
  });
}

test("fake-bin/launchctl logs exact argv JSON boundaries, spawns/kills dispatcher stand-in, supports kickstart -k and disable/enable (F10, F12)", () => {
  const r = runBash(`
    new_tree
    start_old_job
    pid1="$(cat "$DISPATCHER/dispatcher.lock")"
    kill -0 "$pid1"
    grep -qxF "$OLD_LABEL" "$FAKE_LAUNCHCTL_DIR/loaded"

    # Verify JSONL argv log preserves the spaced plist path as a single argument (F10).
    node -e '
      const fs = require("fs");
      const [logPath, uid, plistPath] = process.argv.slice(1);
      const rows = fs.readFileSync(logPath, "utf8").trim().split("\\n").map((l) => JSON.parse(l));
      const boot = rows.find((a) => a[0] === "bootstrap");
      if (!boot) { console.error("missing bootstrap entry"); process.exit(1); }
      if (boot.length !== 3 || boot[1] !== "gui/" + uid || boot[2] !== plistPath) {
        console.error("unexpected bootstrap argv:", boot);
        process.exit(1);
      }
      if (!boot[2].includes(" ")) { console.error("expected space in plist path:", boot[2]); process.exit(1); }
    ' "$FAKE_LAUNCHCTL_LOG" "$(id -u)" "$LAUNCH_AGENTS/$OLD_LABEL.plist"

    "$LAUNCHCTL" kickstart -k "gui/$(id -u)/$OLD_LABEL"
    i=0
    while [ "$i" -lt 30 ] && [ "$(cat "$DISPATCHER/dispatcher.lock")" = "$pid1" ]; do sleep 0.1; i=$((i + 1)); done
    pid2="$(cat "$DISPATCHER/dispatcher.lock")"
    [ "$pid1" != "$pid2" ]
    kill -0 "$pid2"
    if kill -0 "$pid1" 2>/dev/null; then echo "FAIL: pid1 $pid1 still alive after kickstart -k" >&2; exit 1; fi

    "$LAUNCHCTL" bootout "gui/$(id -u)/$OLD_LABEL"
    if kill -0 "$pid2" 2>/dev/null; then echo "FAIL: pid2 $pid2 still alive after bootout" >&2; exit 1; fi
    if [ -e "$FAKE_LAUNCHCTL_DIR/meta/$OLD_LABEL.pid" ]; then echo "FAIL: stale pid file left after bootout" >&2; exit 1; fi

    "$LAUNCHCTL" disable "gui/$(id -u)/$OLD_LABEL"
    rc=0; "$LAUNCHCTL" bootstrap "gui/$(id -u)" "$LAUNCH_AGENTS/$OLD_LABEL.plist" 2>/dev/null || rc=$?
    assert_eq "$rc" "5" "disabled label refuses bootstrap with 5"

    "$LAUNCHCTL" enable "gui/$(id -u)/$OLD_LABEL"
    "$LAUNCHCTL" bootstrap "gui/$(id -u)" "$LAUNCH_AGENTS/$OLD_LABEL.plist"
    "$LAUNCHCTL" print "gui/$(id -u)/$OLD_LABEL" | grep -q "state = running"
  `);
  assert.equal(r.status, 0, r.stdout + r.stderr);
});

test("fake-bin/launchctl FAKE_SLOW_BOOTOUT lingers before unloading and killing PID", () => {
  const started = Date.now();
  const r = runBash(`
    new_tree
    start_old_job
    pid="$(cat "$DISPATCHER/dispatcher.lock")"
    FAKE_SLOW_BOOTOUT=2 "$LAUNCHCTL" bootout "gui/$(id -u)/$OLD_LABEL"
    "$LAUNCHCTL" print "gui/$(id -u)/$OLD_LABEL" | grep -q "state = running"
    kill -0 "$pid"
    while "$LAUNCHCTL" print "gui/$(id -u)/$OLD_LABEL" >/dev/null 2>&1; do sleep 0.2; done
    if kill -0 "$pid" 2>/dev/null; then echo "FAIL: pid $pid still alive after slow bootout" >&2; exit 1; fi
  `);
  const elapsed = Date.now() - started;
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.ok(elapsed >= 1800, `expected slow bootout >= 1.8s, took ${elapsed}ms`);
});

test("fake-bin/launchctl FAKE_NEVER_RUNS stays waiting even during FAKE_SLOW_BOOTOUT, and FAKE_NO_GUI fails (F11, F12)", () => {
  const r = runBash(`
    new_tree
    FAKE_NEVER_RUNS=1 start_old_job
    out="$("$LAUNCHCTL" print "gui/$(id -u)/$OLD_LABEL")"
    if printf '%s\\n' "$out" | grep -q "state = running"; then echo "FAIL: FAKE_NEVER_RUNS reported running: $out" >&2; exit 1; fi
    assert_eq "$out" "state = waiting" "FAKE_NEVER_RUNS state before bootout"

    FAKE_SLOW_BOOTOUT=2 "$LAUNCHCTL" bootout "gui/$(id -u)/$OLD_LABEL"
    during="$("$LAUNCHCTL" print "gui/$(id -u)/$OLD_LABEL")"
    if printf '%s\\n' "$during" | grep -q "state = running"; then echo "FAIL: FAKE_NEVER_RUNS flipped to running during slow bootout: $during" >&2; exit 1; fi
    assert_eq "$during" "state = waiting" "FAKE_NEVER_RUNS state during slow bootout"
    while "$LAUNCHCTL" print "gui/$(id -u)/$OLD_LABEL" >/dev/null 2>&1; do sleep 0.2; done

    rc=0; FAKE_NO_GUI=1 "$LAUNCHCTL" print "gui/$(id -u)" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ]
  `);
  assert.equal(r.status, 0, r.stdout + r.stderr);
});

test("mock-lib new_tree never deletes inherited MOCK_ROOT or signals inherited FAKE_LAUNCHCTL_DIR (F7)", (t) => {
  const external = mkdtempSync(join(tmpdir(), "cf487-external-"));
  t.after(() => rmSync(external, { recursive: true, force: true }));
  const marker = join(external, "keep.txt");
  writeFileSync(marker, "do not delete\n");
  const extLc = join(external, "lc");
  mkdirSync(join(extLc, "meta"), { recursive: true });
  writeFileSync(join(extLc, "meta", "unrelated.pid"), `${process.pid}\n`);

  const r = runBash(`
    new_tree
    [ -f ${JSON.stringify(marker)} ]
  `, { MOCK_ROOT: external, FAKE_LAUNCHCTL_DIR: extLc });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.ok(existsSync(marker), "inherited MOCK_ROOT was deleted by new_tree");
  assert.ok(existsSync(join(extLc, "meta", "unrelated.pid")), "inherited FAKE_LAUNCHCTL_DIR was touched");
});

test("fake-bin/stat returns a different device for FAKE_OTHER_VOLUME including resolved symlinks (F3)", () => {
  const r = runBash(`
    new_tree
    d1="$("$STAT" -L -f %d "$OLDD")"
    d2="$("$STAT" -L -f %d "$CF_SUPPORT")"
    assert_eq "$d1" "$d2" "same volume by default"
    d3="$(FAKE_OTHER_VOLUME="$CF_SUPPORT" "$STAT" -L -f %d "$CF_SUPPORT")"
    [ "$d1" != "$d3" ]

    other="$MOCK_ROOT/other vol"
    mkdir -p "$other"
    rm -rf "$CF_SUPPORT"
    ln -s "$other" "$CF_SUPPORT"
    resolved="$(cd -P "$CF_SUPPORT" && pwd -P)"
    d4="$(FAKE_OTHER_VOLUME="$other" "$STAT" -L -f %d "$resolved")"
    [ "$d1" != "$d4" ]
  `);
  assert.equal(r.status, 0, r.stdout + r.stderr);
});

test("mock-lib cleanup_tree confirms process identity and does not signal an unrelated process after stand-in exits (F7)", () => {
  const r = runBash(`
    new_tree
    start_old_job
    old_pid="$(cat "$FAKE_LAUNCHCTL_DIR/meta/$OLD_LABEL.pid")"
    # Stand-in exits on its own while its PID file remains behind.
    kill -KILL "$old_pid" 2>/dev/null || true
    i=0
    while [ "$i" -lt 20 ] && kill -0 "$old_pid" 2>/dev/null; do sleep 0.05; i=$((i + 1)); done

    # Simulate PID reuse by pointing the stale PID file at an unrelated live process.
    sleep 30 </dev/null >/dev/null 2>&1 &
    unrelated=$!
    trap 'kill -KILL "$unrelated" 2>/dev/null || true; cleanup_tree' EXIT
    printf '%s\\n' "$unrelated" > "$FAKE_LAUNCHCTL_DIR/meta/$OLD_LABEL.pid"

    cleanup_tree
    if ! kill -0 "$unrelated" 2>/dev/null; then
      echo "FAIL: cleanup_tree signalled unrelated process $unrelated" >&2
      exit 1
    fi
    kill -KILL "$unrelated" 2>/dev/null || true
  `);
  assert.equal(r.status, 0, r.stdout + r.stderr);
});

test("fake-bin/launchctl appends complete JSON lines atomically under 48 concurrent calls (F13)", () => {
  const r = runBash(`
    new_tree
    uid="$(id -u)"
    for n in $(seq 1 48); do
      "$LAUNCHCTL" print "gui/$uid" >/dev/null 2>&1 &
    done
    wait

    node -e '
      const fs = require("fs");
      const [logPath, uid] = process.argv.slice(1);
      const lines = fs.readFileSync(logPath, "utf8").trim().split("\\n");
      if (lines.length !== 48) { console.error("expected 48 lines, got", lines.length); process.exit(1); }
      for (let i = 0; i < lines.length; i++) {
        let row;
        try { row = JSON.parse(lines[i]); } catch (e) { console.error("invalid JSON on line", i + 1, lines[i]); process.exit(1); }
        if (!Array.isArray(row) || row.length !== 2 || row[0] !== "print" || row[1] !== "gui/" + uid) {
          console.error("unexpected row on line", i + 1, row);
          process.exit(1);
        }
      }
    ' "$FAKE_LAUNCHCTL_LOG" "$uid"
  `);
  assert.equal(r.status, 0, r.stdout + r.stderr);
});
