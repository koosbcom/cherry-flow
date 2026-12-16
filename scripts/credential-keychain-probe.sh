#!/usr/bin/env bash
# Spike CF-298: which Keychain and which attributes let an ad hoc signed CLI inside an .app write and read a
# credential without a permission prompt, also after a rebuild changes its cdhash.
# Variants: (b) data protection keychain, (c) login keychain, (e) a `swift test` process using the attributes that passed.
# Everything lives under $TMPDIR; the only Keychain items touched use the service "Cherry Flow credentials probe"
# and account names unique to this run. Exits 0 once every variant was tried, whatever the outcome; the table is the result.
set -uo pipefail

SERVICE="Cherry Flow credentials probe"
LIMIT=20 # seconds per call; a call that hangs is waiting on a permission prompt
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cf-keychain-probe.XXXXXX")" || { echo "setup error: mktemp failed"; exit 1; }
[ -n "$WORK" ] && [ -d "$WORK" ] || { echo "setup error: no work folder"; exit 1; }
RUN_ID="$(basename "$WORK" | sed 's/^cf-keychain-probe\.//')-$$" # accounts unique to this run, so parallel runs never meet
APP="$WORK/second/Probe.app"
CLI="$APP/Contents/MacOS/probe-cli"
echo "Work folder: $WORK · run id: $RUN_ID"

command -v swiftc >/dev/null || { echo "setup error: swiftc not found"; exit 1; }

# Shared Keychain code: compiled into the CLI and into the SwiftPM test of variant (e).
cat > "$WORK/KeychainOps.swift" <<'SWIFT'
import Foundation
import Security

let probeService = "Cherry Flow credentials probe"
// Invented value with a space, quotes, an accent and a line break: the old `security` path refuses all of these.
let probeValue1 = "probe value \"quoted\" ação\nsecond line"
let probeValue2 = "updated 'value' çé\nline two"

// b = data protection keychain; c = login keychain asking for WhenUnlockedThisDeviceOnly; c0 = login keychain, default accessibility.
func probeQuery(_ variant: String, account: String) -> [String: Any] {
    var q: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: probeService,
        kSecAttrAccount as String: account,
    ]
    if variant == "b" { q[kSecUseDataProtectionKeychain as String] = true }
    return q
}

// Returns the OSStatus and a note: for reads whether the value matched, for check the stored kSecAttrAccessible.
func probeOp(_ variant: String, _ op: String, account: String) -> (Int32, String) {
    let q = probeQuery(variant, account: account)
    switch op {
    case "add":
        var a = q
        a[kSecValueData as String] = Data(probeValue1.utf8)
        if variant != "c0" { a[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly }
        return (SecItemAdd(a as CFDictionary, nil), "")
    case "read1", "read2":
        var r = q
        r[kSecReturnData as String] = true
        r[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let s = SecItemCopyMatching(r as CFDictionary, &out)
        let want = op == "read1" ? probeValue1 : probeValue2
        let got = (out as? Data).flatMap { String(data: $0, encoding: .utf8) }
        return (s, s == errSecSuccess ? (got == want ? "match" : "mismatch") : "")
    case "update":
        let u: [String: Any] = [kSecValueData as String: Data(probeValue2.utf8)]
        return (SecItemUpdate(q as CFDictionary, u as CFDictionary), "")
    case "delete":
        return (SecItemDelete(q as CFDictionary), "")
    case "check":
        // Attributes only, never the data: proves whether the item is there without asking for the secret.
        var r = q
        r[kSecReturnAttributes as String] = true
        r[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let s = SecItemCopyMatching(r as CFDictionary, &out)
        let acc = (out as? [String: Any])?[kSecAttrAccessible as String] as? String
        let want = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        return (s, s == errSecSuccess ? (acc == nil ? "accnone" : (acc == want ? "accapplied" : "accother")) : "")
    default:
        return (-50, "unknownop")
    }
}
SWIFT

cat > "$WORK/main.swift" <<'SWIFT'
import Foundation
#if REBUILD
let buildStamp = "second build RUN_ID_STAMP"
#else
let buildStamp = "first build RUN_ID_STAMP"
#endif
let args = CommandLine.arguments
guard args.count == 4 else { print("usage: probe-cli <b|c|c0> <add|read1|read2|update|delete|check> <account>"); exit(64) }
let (status, note) = probeOp(args[1], args[2], account: args[3])
print("status=\(status) note=\(note) build=\(buildStamp)")
SWIFT

# The run id goes into both builds, so their cdhashes are new on every run: an approval given to an earlier run's
# binary cannot make this run's read after the rebuild look prompt-free.
sed -i '' "s/RUN_ID_STAMP/$RUN_ID/" "$WORK/main.swift"

# A throwaway main executable, so probe-cli sits in the app as a helper, like cherry-flow next to CherryFlow.
cat > "$WORK/stub.swift" <<'SWIFT'
print("Probe app stub")
SWIFT

# Builds and signs $1 (an .app path) in the order scripts/build-app.sh uses: helper first, then the app.
# Prints the helper's cdhash; returns non-zero on any failure.
build_app() { # $1 app path, $2 extra swiftc flags
  local app="$1" log="$WORK/build.log" hash
  rm -rf "$app" && mkdir -p "$app/Contents/MacOS" || return 1
  swiftc -O -o "$app/Contents/MacOS/Probe" "$WORK/stub.swift" >>"$log" 2>&1 || return 1
  swiftc -O $2 -o "$app/Contents/MacOS/probe-cli" "$WORK/KeychainOps.swift" "$WORK/main.swift" >>"$log" 2>&1 || return 1
  cat > "$app/Contents/Info.plist" <<'PLIST' || return 1
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.cherryflow.keychain-probe</string>
<key>CFBundleExecutable</key><string>Probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
  # The same ad hoc signatures scripts/build-app.sh gives the real app; nothing else about signing is touched.
  codesign --force --sign - "$app/Contents/MacOS/probe-cli" >>"$log" 2>&1 || return 1
  codesign --force --sign - "$app" >>"$log" 2>&1 || return 1
  hash="$(codesign -dvvv "$app/Contents/MacOS/probe-cli" 2>&1 | sed -n 's/^CDHash=//p')"
  [ -n "$hash" ] || return 1
  echo "  signed: $(codesign -dvvv "$app/Contents/MacOS/probe-cli" 2>&1 | grep -E '^Identifier=') cdhash=$hash" >&2
  echo "$hash"
}

# Every process a call started: its children, their children, and so on.
descendants() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do echo "$c"; descendants "$c"; done; }

# Kills a call's whole process group and every descendant, then waits until none is left, so nothing it started
# can still touch the Keychain while the script cleans up.
reap() { # $1 pid that leads its own process group
  local pids i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    pids="$(descendants "$1"; pgrep -g "$1" 2>/dev/null)"
    [ -n "$pids" ] || kill -0 "$1" 2>/dev/null || return 0
    kill -9 -- "-$1" 2>/dev/null; kill -9 $pids 2>/dev/null
    sleep 0.5
  done
  echo "  warning: processes of call $1 still running after 5 s" >&2
}

# Runs an executable with a $LIMIT second cap ($TIMED_LIMIT overrides), in its own process group. Prints its output,
# or "timeout" only when the watchdog reached the limit and killed it. The watchdog holds no pipe and stops as soon
# as the call ends. Sets TIMED_RC to the call's exit code.
TIMED_RC=0
timed() {
  local out="$WORK/call.out" flag="$WORK/timedout" pid watcher
  rm -f "$flag"
  perl -e 'setpgrp(0, 0); exec @ARGV or die "exec failed: $!\n"' -- "$@" >"$out" 2>&1 &
  pid=$!
  ( trap 'exit 0' TERM; sleep "${TIMED_LIMIT:-$LIMIT}" & wait $!
    if kill -0 "$pid" 2>/dev/null; then : >"$flag"; kill -9 -- "-$pid" 2>/dev/null; kill -9 "$pid" 2>/dev/null; fi ) >/dev/null 2>&1 </dev/null &
  watcher=$!
  wait "$pid" 2>/dev/null; TIMED_RC=$?
  pkill -P "$watcher" 2>/dev/null; kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
  reap "$pid"
  if [ -e "$flag" ]; then echo "timeout"; else cat "$out"; fi
}

# One CLI call; echoes the status number, "timeout", "crash", or the status plus "(mismatch)".
call() { # $1 binary, $2 variant, $3 op, $4 account
  local line status note
  line="$(timed "$1" "$2" "$3" "$4")"
  echo "  $2 $3 -> $line" >&2
  if [ "$line" = "timeout" ]; then echo "timeout"; return; fi
  status="$(sed -n 's/^status=\([-0-9]*\).*/\1/p' <<<"$line")"
  note="$(sed -n 's/.* note=\([a-z]*\).*/\1/p' <<<"$line")"
  [ -n "$status" ] || status="crash"
  if [ "$note" = "mismatch" ]; then echo "$status(mismatch)"; else echo "$status"; fi
}
# `call` runs in $(…); this reads the note of the last call from its output file.
last_note() { sed -n 's/.* note=\([a-z]*\).*/\1/p' "$WORK/call.out" 2>/dev/null; }

classify() { # $1 wrote (0/1), $2 left, rest: cells; prints ok | prompts | fails
  local wrote="$1" left="$2" result="ok" cell; shift 2
  for cell in "$@"; do
    case "$cell" in 0) ;; timeout) result="prompts" ;; *) [ "$result" = "prompts" ] || result="fails" ;; esac
  done
  # An item still there, or not proven gone, is a failure whatever the calls said (also when the write timed out).
  if [ "$left" != "-25300" ]; then result="fails"; fi
  echo "$result"
}

TABLE=()
DIRTY=0           # 1 when an item may be left over; the work folder is kept so its creator can delete it
C_ATTR="c"        # the attributes (c) ends up with: c (WhenUnlockedThisDeviceOnly proven stored) or c0 (default)
C_ACC_NOTE="not checked"
ROW_b="" ROW_c=""

run_cli_variant() { # $1 variant (b|c)
  local v="$1" acct="cli-$1-$RUN_ID" first="$WORK/first-$1/Probe.app" h1 h2=""
  local add read1="-" reread="-" attrs2="-" update="-" read2="-" del="-" left wrote=0 result acc
  echo "Variant ($v), account $acct" >&2
  if ! h1="$(build_app "$first" "")"; then
    tail -20 "$WORK/build.log"
    TABLE+=("$v | - | - | - | - | - | - | fails (first build, see $WORK/build.log)")
    eval "ROW_$1=fails"; return
  fi
  local firstcli="$first/Contents/MacOS/probe-cli"
  add="$(call "$firstcli" "$v" add "$acct")"
  [ "$add" = "0" ] && wrote=1
  if [ "$v" = "c" ] && [ "$wrote" = 1 ]; then
    # Did the login keychain keep kSecAttrAccessibleWhenUnlockedThisDeviceOnly? Only a stored value counts.
    call "$firstcli" "$v" check "$acct" >/dev/null; acc="$(last_note)"
    case "$acc" in
      accapplied) C_ACC_NOTE="stored as WhenUnlockedThisDeviceOnly" ;;
      accnone) C_ACC_NOTE="accepted on write but not stored (the item has no kSecAttrAccessible)"; C_ATTR="c0" ;;
      accother) C_ACC_NOTE="stored with another value"; C_ATTR="c0" ;;
      *) C_ACC_NOTE="could not be read back"; C_ATTR="c0" ;;
    esac
  elif [ "$v" = "c" ]; then
    C_ACC_NOTE="write did not succeed ($add)"; C_ATTR="c0"
  fi
  if [ "$wrote" = 1 ]; then
    read1="$(call "$firstcli" "$v" read1 "$acct")"
    # The rebuild: same source, another compile flag, signed again. The first build stays as the creator for cleanup.
    if h2="$(build_app "$APP" "-D REBUILD")" && [ "$h1" != "$h2" ]; then
      echo "  cdhash $h1 -> $h2" >&2
      reread="$(call "$CLI" "$v" read1 "$acct")"
      attrs2="$(call "$CLI" "$v" check "$acct")" # attribute-only lookup by the rebuilt binary
      update="$(call "$CLI" "$v" update "$acct")"
      read2="$(call "$CLI" "$v" read2 "$acct")"
      del="$(call "$CLI" "$v" delete "$acct")"
    else
      echo "  rebuild failed or kept the cdhash ($h1 -> ${h2:-none}); post-rebuild calls skipped" >&2
      reread="rebuild-failed"
    fi
  fi
  # Cleanup starts from the lookup, not from what the write said: a write that timed out may still have landed.
  # Confirm with the binary that created the item, and delete as that binary unless the item is proven gone.
  left="$(call "$firstcli" "$v" check "$acct")"
  local found=0
  if [ "$left" != "-25300" ]; then
    found=1
    call "$firstcli" "$v" delete "$acct" >/dev/null
    left="$(call "$firstcli" "$v" check "$acct")"
  fi
  [ "$left" = "-25300" ] || DIRTY=1
  result="$(classify "$wrote" "$left" "$add" "$read1" "$reread" "$attrs2" "$update" "$read2" "$del")"
  # "nothing written" only when the write gave a definite error and cleanup found nothing; a write that timed out
  # or an item found by the cleanup leaves the bare status.
  if [ "$wrote" = 0 ] && [ "$found" = 0 ] && [ "$left" = "-25300" ] && [[ "$add" =~ ^-?[0-9]+$ ]]; then
    left="${left} (nothing written)"
  fi
  eval "ROW_$1=\$result"
  [ "$reread" = "-" ] || reread="$reread (attrs: $attrs2)"
  TABLE+=("$v | $add | $read1 | $reread | $update (read: $read2) | $del | $left | $result")
}

run_cli_variant b
run_cli_variant c

# Variant (e): a SwiftPM test process outside the repo, with the attributes of the variants that passed.
E_VARIANTS=""
[ "$ROW_b" = "ok" ] && E_VARIANTS="b"
[ "$ROW_c" = "ok" ] && E_VARIANTS="$E_VARIANTS $C_ATTR"
E_VARIANTS="$(echo $E_VARIANTS)"
[ -n "$E_VARIANTS" ] || E_VARIANTS="$C_ATTR" # nothing passed: test the attributes the decision falls back to
PKG="$WORK/spm-probe"
mkdir -p "$PKG/Tests/ProbeTests"
cp "$WORK/KeychainOps.swift" "$PKG/Tests/ProbeTests/"
cat > "$PKG/Package.swift" <<'SWIFT'
// swift-tools-version:5.10
import PackageDescription
let package = Package(name: "KeychainProbe", platforms: [.macOS(.v14)],
                      targets: [.testTarget(name: "ProbeTests", path: "Tests/ProbeTests")])
SWIFT
cat > "$PKG/Tests/ProbeTests/ProbeTests.swift" <<'SWIFT'
import Foundation
import Testing

// Runs one call on another thread and gives up after 20 s. A Keychain call cannot be cancelled, so a timeout ends the
// whole process at once (exit 3): no call is left running while the script cleans up from a fresh process.
func timedOp(_ v: String, _ op: String, _ account: String, _ done: [String], tag: String = "ETIMEOUT") -> String {
    final class Box: @unchecked Sendable { var status: Int32 = 0; var note = "" }
    let sem = DispatchSemaphore(value: 0), box = Box()
    Thread.detachNewThread { (box.status, box.note) = probeOp(v, op, account: account); sem.signal() }
    if sem.wait(timeout: .now() + 20) == .timedOut {
        print("\(tag) \(v) \(op) " + done.joined(separator: " "))
        fflush(stdout)
        exit(3)
    }
    return box.note == "mismatch" ? "\(box.status)(mismatch)" : "\(box.status)"
}

@Suite struct ProbeTests {
    @Test func keychainFromSwiftTest() {
        let env = ProcessInfo.processInfo.environment
        let variants = (env["PROBE_VARIANTS"] ?? "").split(separator: " ").map(String.init)
        let run = env["PROBE_RUN_ID"] ?? "norun"
        for v in variants {
            let account = "spm-\(v)-\(run)"
            if let mode = env["PROBE_MODE"], mode.hasPrefix("cleanup-") {
                // One cleanup call per process, capped at 20 s; a timeout prints ECLEANTIMEOUT and ends only this
                // process, so the script can still run the check and the other profiles in fresh ones.
                let op = String(mode.dropFirst("cleanup-".count))
                print("ECLEAN \(v) \(op) " + timedOp(v, op, account, [], tag: "ECLEANTIMEOUT"))
                continue
            }
            var cells: [String] = []
            for op in ["add", "read1", "update", "read2", "delete", "check"] { cells.append(timedOp(v, op, account, cells)) }
            if cells.last != "-25300" { _ = timedOp(v, "delete", account, cells); cells[cells.count - 1] = timedOp(v, "check", account, cells) }
            print("EROW \(v) " + cells.joined(separator: " "))
        }
    }
}
SWIFT
echo "Variant (e): swift test in $PKG with: $E_VARIANTS" >&2
spm_test() { # $1 run | cleanup-delete | cleanup-check, $2 limit, $3 profiles; run through `timed`, which reaps the tree
  TIMED_LIMIT="$2" timed /usr/bin/env PROBE_VARIANTS="${3:-$E_VARIANTS}" PROBE_RUN_ID="$RUN_ID" PROBE_MODE="$1" \
    swift test --skip-build --package-path "$PKG"
}
# PIDs of every process whose command line contains the temporary package path, compared as a plain string (no
# regex, so brackets or dots in $TMPDIR cannot hide swiftpm-testing-helper or the test bundle). The path reaches awk
# through the environment, so awk's own command line never matches.
pkg_pids() { ps -axww -o pid=,command= | PROBE_PKG="$PKG" awk -v me="$$" 'index($0, ENVIRON["PROBE_PKG"]) && $1 != me { print $1 }'; }
# Kills those processes every 0.5 s for up to 10 s; returns 1 if any is still running, 0 once none is left.
kill_pkg_procs() {
  local pids _
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    pids="$(pkg_pids)"
    [ -n "$pids" ] || return 0
    kill -9 $pids 2>/dev/null
    sleep 0.5
  done
  [ -z "$(pkg_pids)" ]
}
if (cd "$PKG" && swift build --build-tests >"$WORK/spm-build.log" 2>&1); then
  spm_test run 300 >"$WORK/spm-test.log"; E_RC=$TIMED_RC
  grep -E '^(EROW|ETIMEOUT)' "$WORK/spm-test.log" | sed 's/^/  /' >&2
  echo "  swift test exit code: $E_RC" >&2
  # swiftpm-testing-helper and the test bundle can outlive `swift test` after being reparented. Every process whose
  # command line names the temporary package is killed, for up to 10 s, before any cleanup delete or check.
  E_HELPER_ALIVE=0
  kill_pkg_procs || E_HELPER_ALIVE=1
  : >"$WORK/spm-clean.log"
  if [ "$E_RC" != 0 ] && [ "$E_HELPER_ALIVE" = 0 ]; then
    # No process of the run is left, so no call is pending. Each cleanup call runs in its own fresh test process
    # (delete, then check, per profile), and its processes are killed and confirmed gone before the next one.
    for v in $E_VARIANTS; do
      for op in delete check; do
        spm_test "cleanup-$op" 120 "$v" >>"$WORK/spm-clean.log"
        kill_pkg_procs || { E_HELPER_ALIVE=1; break 2; }
      done
    done
    grep -E '^(ECLEAN|ECLEANTIMEOUT)' "$WORK/spm-clean.log" | sed 's/^/  /' >&2
  fi
  if [ "$E_HELPER_ALIVE" = 1 ]; then
    DIRTY=1
    echo "  WARNING: processes of $PKG still running after 10 s; (e) cleanup not proven" >&2
    for v in $E_VARIANTS; do TABLE+=("e ($v attrs) | - | - | - | - | - | not checked | fails (helper still running)"); done
  fi
  for v in $E_VARIANTS; do
    [ "$E_HELPER_ALIVE" = 1 ] && break
    line="$(grep "^EROW $v " "$WORK/spm-test.log" | head -1)"
    clean="$(grep "^ECLEAN $v check " "$WORK/spm-clean.log" | awk '{print $4}')"
    grep -q "^ECLEANTIMEOUT $v check" "$WORK/spm-clean.log" && clean="timeout"
    if [ -n "$line" ] && [ "$E_RC" = 0 ]; then
      read -r _ _ add read1 update read2 del left <<<"$line"
      wrote=0; [ "$add" = "0" ] && wrote=1
      result="$(classify "$wrote" "$left" "$add" "$read1" "$update" "$read2" "$del")"
      [ "$left" = "-25300" ] || DIRTY=1
      [ "$wrote" = 0 ] && [ "$left" = "-25300" ] && left="${left} (nothing written)"
      TABLE+=("e ($v attrs) | $add | $read1 | - | $update (read: $read2) | $del | $left | $result")
    elif grep -q "^ETIMEOUT $v " "$WORK/spm-test.log"; then
      # Keep the results already in hand and put "timeout" in the column of the call that hung.
      read -r _ _ op done_cells <<<"$(grep "^ETIMEOUT $v " "$WORK/spm-test.log" | head -1)"
      cells=(- - - - - -); i=0
      for c in $done_cells; do cells[$i]="$c"; i=$((i + 1)); done
      case "$op" in add) i=0 ;; read1) i=1 ;; update) i=2 ;; read2) i=3 ;; delete) i=$([ "$i" -ge 6 ] && echo 5 || echo 4) ;; check) i=5 ;; esac
      cells[$i]="timeout"
      left="${clean:-unknown}"
      [ "$left" = "-25300" ] || DIRTY=1
      result="$(classify 0 "$left" "${cells[@]:0:5}")"
      [ "${cells[5]}" = "timeout" ] && [ "$result" = "ok" ] && result="prompts"
      TABLE+=("e ($v attrs) | ${cells[0]} | ${cells[1]} | - | ${cells[2]} (read: ${cells[3]}) | ${cells[4]} | $left | $result")
    else
      [ "$clean" = "-25300" ] || DIRTY=1
      TABLE+=("e ($v attrs) | - | - | - | - | - | ${clean:-unknown} | fails (swift test exit $E_RC, no full result; see $WORK/spm-test.log)")
    fi
  done
else
  tail -20 "$WORK/spm-build.log"
  TABLE+=("e | - | - | - | - | - | - | fails (build, see $WORK/spm-build.log)")
fi

if [ "$ROW_b" = "ok" ]; then CHOSEN="b (data protection keychain)"; else CHOSEN="c (login keychain)"; fi

echo
echo "Service: $SERVICE · run id: $RUN_ID · macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "Cells are OSStatus values: 0 ok, -25300 errSecItemNotFound, -34018 errSecMissingEntitlement, -25293 errSecAuthFailed; timeout = no answer in ${LIMIT}s (a prompt)."
echo
echo "variante | grava | lê | lê após rebuild | update | delete | sobra | status"
echo "--- | --- | --- | --- | --- | --- | --- | ---"
printf '%s\n' "${TABLE[@]}"
echo
echo "Chosen: $CHOSEN"
if [ "$ROW_b" != "ok" ]; then
  echo "kSecAttrAccessibleWhenUnlockedThisDeviceOnly in (c): $C_ACC_NOTE"
  if [ "$C_ATTR" = "c" ]; then echo "Attributes for (c): kSecAttrAccessibleWhenUnlockedThisDeviceOnly"
  else echo "Attributes for (c): default accessibility (no kSecAttrAccessible)"; fi
fi
if [ "$DIRTY" = 1 ]; then
  echo "WARNING: an item may be left over; kept $WORK so the binary that created it can delete it."
else
  rm -rf "$WORK"
fi
exit 0
