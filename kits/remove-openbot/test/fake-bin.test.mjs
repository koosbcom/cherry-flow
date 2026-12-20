// Unit tests for test/fake-bin/launchctl and test/fake-bin/stat.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const KIT = dirname(dirname(fileURLToPath(import.meta.url)));

function runBash(body) {
  return spawnSync("bash", ["-euo", "pipefail", "-c", `KIT=${JSON.stringify(KIT)}\nsource "$KIT/test/mock-lib.sh"\n${body}`], {
    encoding: "utf8",
  });
}

test("fake-bin/launchctl logs argv, spawns/kills dispatcher stand-in, supports kickstart -k and disable/enable", () => {
  const r = runBash(`
    new_tree
    start_old_job
    pid1="$(cat "$DISPATCHER/dispatcher.lock")"
    kill -0 "$pid1"
    grep -q "^bootstrap gui/$(id -u) " "$FAKE_LAUNCHCTL_LOG"
    grep -qxF "$OLD_LABEL" "$FAKE_LAUNCHCTL_DIR/loaded"

    "$LAUNCHCTL" kickstart -k "gui/$(id -u)/$OLD_LABEL"
    i=0
    while [ "$i" -lt 30 ] && [ "$(cat "$DISPATCHER/dispatcher.lock")" = "$pid1" ]; do sleep 0.1; i=$((i + 1)); done
    pid2="$(cat "$DISPATCHER/dispatcher.lock")"
    [ "$pid1" != "$pid2" ]
    kill -0 "$pid2"
    ! kill -0 "$pid1" 2>/dev/null

    "$LAUNCHCTL" bootout "gui/$(id -u)/$OLD_LABEL"
    ! kill -0 "$pid2" 2>/dev/null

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
    ! kill -0 "$pid" 2>/dev/null
  `);
  const elapsed = Date.now() - started;
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.ok(elapsed >= 1800, `expected slow bootout >= 1.8s, took ${elapsed}ms`);
});

test("fake-bin/launchctl FAKE_NEVER_RUNS and FAKE_NO_GUI modes", () => {
  const r = runBash(`
    new_tree
    FAKE_NEVER_RUNS=1 start_old_job
    out="$("$LAUNCHCTL" print "gui/$(id -u)/$OLD_LABEL")"
    ! printf '%s\\n' "$out" | grep -q "state = running"

    rc=0; FAKE_NO_GUI=1 "$LAUNCHCTL" print "gui/$(id -u)" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ]
  `);
  assert.equal(r.status, 0, r.stdout + r.stderr);
});

test("fake-bin/stat returns a different device for FAKE_OTHER_VOLUME", () => {
  const r = runBash(`
    new_tree
    d1="$("$STAT" -f %d "$OLDD")"
    d2="$("$STAT" -f %d "$CF_SUPPORT")"
    assert_eq "$d1" "$d2" "same volume by default"
    d3="$(FAKE_OTHER_VOLUME="$CF_SUPPORT" "$STAT" -f %d "$CF_SUPPORT")"
    [ "$d1" != "$d3" ]
  `);
  assert.equal(r.status, 0, r.stdout + r.stderr);
});
