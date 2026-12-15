#!/usr/bin/env bash
# Spike CF-298: which Keychain and which attributes let an ad hoc signed CLI inside an .app write and read a
# credential without a permission prompt, also after a rebuild changes its cdhash.
# Variants: (b) data protection keychain, (c) login keychain, (e) a `swift test` process using the attributes that passed.
# Everything lives under $TMPDIR; the only Keychain items touched use the service "Cherry Flow credentials probe".
# Exits 0 once every variant was tried, whatever the outcome; the table is the result.
set -uo pipefail

SERVICE="Cherry Flow credentials probe"
LIMIT=20 # seconds per call; a call that hangs is waiting on a permission prompt
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cf-keychain-probe.XXXXXX")"
APP="$WORK/Probe.app"
CLI="$APP/Contents/MacOS/probe-cli"
KEEP="$WORK/first/Probe.app" # the first build, kept so cleanup can still act as the item's creator
echo "Work folder: $WORK"

command -v swiftc >/dev/null || { echo "swiftc not found"; exit 1; }

# Shared Keychain code: compiled into the CLI and into the SwiftPM test of variant (e).
cat > "$WORK/KeychainOps.swift" <<'SWIFT'
import Foundation
import Security

let probeService = "Cherry Flow credentials probe"
// Invented value with a space, quotes, an accent and a line break: the old `security` path refuses all of these.
let probeValue1 = "probe value \"quoted\" ação\nsecond line"
let probeValue2 = "updated 'value' çé\nline two"

// b = data protection keychain; c = login keychain with WhenUnlockedThisDeviceOnly; c0 = login keychain, default accessibility.
func probeQuery(_ variant: String, account: String) -> [String: Any] {
    var q: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: probeService,
        kSecAttrAccount as String: account,
    ]
    if variant == "b" { q[kSecUseDataProtectionKeychain as String] = true }
    return q
}

// Returns the OSStatus and, for reads, whether the value matched.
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
        // Attributes only, never the data: proves whether the item is still there without asking for the secret.
        var r = q
        r[kSecReturnAttributes as String] = true
        r[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        return (SecItemCopyMatching(r as CFDictionary, &out), "")
    default:
        return (-50, "unknown op")
    }
}
SWIFT

cat > "$WORK/main.swift" <<'SWIFT'
import Foundation
#if REBUILD
let buildStamp = "second build"
#else
let buildStamp = "first build"
#endif
let args = CommandLine.arguments
guard args.count == 3 else { print("usage: probe-cli <b|c|c0> <add|read1|read2|update|delete|check>"); exit(64) }
let (status, note) = probeOp(args[1], args[2], account: "cli-variant-" + (args[1] == "c0" ? "c" : args[1]))
print("status=\(status) note=\(note) build=\(buildStamp)")
SWIFT

build_cli() { # $1: extra swiftc flags
  mkdir -p "$APP/Contents/MacOS"
  swiftc -O $1 -o "$CLI" "$WORK/KeychainOps.swift" "$WORK/main.swift" >"$WORK/swiftc.log" 2>&1 || { cat "$WORK/swiftc.log"; exit 1; }
  cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.cherryflow.keychain-probe</string>
<key>CFBundleExecutable</key><string>probe-cli</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
  # The same ad hoc signature scripts/build-app.sh gives the real app; nothing else about signing is touched.
  codesign --force --sign - "$APP" 2>>"$WORK/swiftc.log" || { cat "$WORK/swiftc.log"; exit 1; }
  codesign -dvvv "$CLI" 2>&1 | sed -n 's/^CDHash=//p'
}

# Runs a command with a $LIMIT second cap. Prints its output; prints "timeout" when it had to be killed.
timed() {
  local out="$WORK/call.out" pid watcher rc
  "$@" >"$out" 2>&1 &
  pid=$!
  ( sleep "$LIMIT"; kill -9 "$pid" 2>/dev/null ) &
  watcher=$!
  wait "$pid" 2>/dev/null; rc=$?
  kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
  if [ "$rc" -eq 137 ]; then echo "timeout"; else cat "$out"; fi
}

# One CLI call; echoes the status number, "timeout", or the status plus "mismatch".
call() { # $1 binary, $2 variant, $3 op
  local line status note
  line="$(timed "$1" "$2" "$3")"
  echo "  $2 $3 -> $line" >&2
  if [ "$line" = "timeout" ]; then echo "timeout"; return; fi
  status="$(sed -n 's/^status=\([-0-9]*\).*/\1/p' <<<"$line")"
  note="$(sed -n 's/.* note=\([a-z]*\).*/\1/p' <<<"$line")"
  [ -n "$status" ] || status="crash"
  if [ "$note" = "mismatch" ]; then echo "$status(mismatch)"; else echo "$status"; fi
}

TABLE=()
CHOSEN_C_ATTR="c"

run_cli_variant() { # $1 variant label (b|c)
  local v="$1" add read1 reread update read2 del left wrote=0 result="ok"
  echo "Variant ($v)" >&2
  rm -rf "$WORK/first" "$APP"
  CDHASH1="$(build_cli "")"
  mkdir -p "$WORK/first" && cp -R "$APP" "$KEEP"
  # A leftover from an earlier run would make SecItemAdd return -25299.
  call "$CLI" "$v" delete >/dev/null
  add="$(call "$CLI" "$v" add)"
  if [ "$v" = "c" ] && [ "$add" != "0" ] && [ "$add" != "timeout" ]; then
    # The login keychain refused WhenUnlockedThisDeviceOnly: retry with its default accessibility.
    echo "  (c) refused kSecAttrAccessibleWhenUnlockedThisDeviceOnly ($add); retrying without it" >&2
    v="c0"; CHOSEN_C_ATTR="c0"
    add="$(call "$CLI" "$v" add)"
  fi
  [ "$add" = "0" ] && wrote=1
  read1="$(call "$CLI" "$v" read1)"
  CDHASH2="$(build_cli "-D REBUILD")"
  echo "  cdhash $CDHASH1 -> $CDHASH2" >&2
  [ "$CDHASH1" != "$CDHASH2" ] || echo "  warning: the rebuild kept the same cdhash" >&2
  reread="$(call "$CLI" "$v" read1)"
  update="$(call "$CLI" "$v" update)"
  read2="$(call "$CLI" "$v" read2)"
  del="$(call "$CLI" "$v" delete)"
  left="$(call "$CLI" "$v" check)"
  if [ "$left" != "-25300" ]; then
    # Cleanup: the rebuilt binary could not delete it, so try again as the first build, which created it.
    call "$KEEP/Contents/MacOS/probe-cli" "$v" delete >/dev/null
    left="$(call "$CLI" "$v" check)"
    [ "$left" = "-25300" ] || left="$(call "$KEEP/Contents/MacOS/probe-cli" "$v" check)"
  fi
  for cell in "$add" "$read1" "$reread" "$update" "$read2" "$del"; do
    case "$cell" in
      0) ;;
      timeout) result="prompts" ;;
      *) [ "$result" = "prompts" ] || result="fails" ;;
    esac
  done
  [ "$wrote" = 1 ] || left="${left} (nothing written)"
  eval "ROW_$1=\$result"
  TABLE+=("$v | $add | $read1 | $reread | $update (read: $read2) | $del | $left | $result")
}

run_cli_variant b
run_cli_variant c

# Variant (e): a SwiftPM test process outside the repo, with the attributes of the variants that passed.
E_VARIANTS=""
[ "$ROW_b" = "ok" ] && E_VARIANTS="b"
[ "$ROW_c" = "ok" ] && E_VARIANTS="$E_VARIANTS $CHOSEN_C_ATTR"
[ -n "${E_VARIANTS// /}" ] || E_VARIANTS="$CHOSEN_C_ATTR" # nothing passed: test the attributes the decision falls back to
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

// Runs one call on another thread and gives up after 20 s, so a permission prompt shows up as "timeout".
func timedOp(_ v: String, _ op: String) -> String {
    final class Box: @unchecked Sendable { var status: Int32 = 0; var note = "" }
    let done = DispatchSemaphore(value: 0), box = Box()
    Thread.detachNewThread { (box.status, box.note) = probeOp(v, op, account: "spm-variant-" + v); done.signal() }
    if done.wait(timeout: .now() + 20) == .timedOut { return "timeout" }
    return box.note == "mismatch" ? "\(box.status)(mismatch)" : "\(box.status)"
}

@Suite struct ProbeTests {
    @Test func keychainFromSwiftTest() {
        let variants = (ProcessInfo.processInfo.environment["PROBE_VARIANTS"] ?? "c").split(separator: " ").map(String.init)
        for v in variants {
            _ = timedOp(v, "delete")
            var cells: [String] = []
            for op in ["add", "read1", "update", "read2", "delete", "check"] { cells.append(timedOp(v, op)) }
            if cells.last != "-25300" { _ = timedOp(v, "delete"); cells[cells.count - 1] = timedOp(v, "check") }
            print("EROW \(v) " + cells.joined(separator: " "))
        }
    }
}
SWIFT
echo "Variant (e): swift test in $PKG with: $E_VARIANTS" >&2
if (cd "$PKG" && swift build --build-tests >"$WORK/spm-build.log" 2>&1); then
  (cd "$PKG" && PROBE_VARIANTS="$E_VARIANTS" swift test --skip-build >"$WORK/spm-test.log" 2>&1)
  grep '^EROW' "$WORK/spm-test.log" | sed 's/^/  /' >&2
  while read -r _ v add read1 update read2 del left; do
    result="ok"
    for cell in "$add" "$read1" "$update" "$read2" "$del"; do
      case "$cell" in 0) ;; timeout) result="prompts" ;; *) [ "$result" = "prompts" ] || result="fails" ;; esac
    done
    [ "$add" = "0" ] || left="${left} (nothing written)"
    TABLE+=("e ($v attrs) | $add | $read1 | - | $update (read: $read2) | $del | $left | $result")
  done < <(grep '^EROW' "$WORK/spm-test.log")
  grep -q '^EROW' "$WORK/spm-test.log" || TABLE+=("e | - | - | - | - | - | - | fails (no output, see $WORK/spm-test.log)")
else
  tail -20 "$WORK/spm-build.log"
  TABLE+=("e | - | - | - | - | - | - | fails (build, see $WORK/spm-build.log)")
fi

if [ "$ROW_b" = "ok" ]; then CHOSEN="b (data protection keychain)"; else CHOSEN="c (login keychain)"; fi
[ "$CHOSEN_C_ATTR" = "c0" ] && C_NOTE=" without kSecAttrAccessible (refused)" || C_NOTE=" with kSecAttrAccessibleWhenUnlockedThisDeviceOnly"

echo
echo "Service: $SERVICE · macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "Cells are OSStatus values: 0 ok, -25300 errSecItemNotFound, -34018 errSecMissingEntitlement, -25293 errSecAuthFailed; timeout = no answer in ${LIMIT}s (a prompt)."
echo
echo "variante | grava | lê | lê após rebuild | update | delete | sobra | status"
echo "--- | --- | --- | --- | --- | --- | --- | ---"
printf '%s\n' "${TABLE[@]}"
echo
echo "Chosen: $CHOSEN"
[ "$ROW_b" = "ok" ] || echo "Attributes for (c):$C_NOTE"
rm -rf "$WORK/first" "$APP"
exit 0
