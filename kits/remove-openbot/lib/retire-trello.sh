# Sourced by apply.sh. Retires the Trello Keychain items once the owner has deleted them by hand:
# removes "keychain" from config.json and the Keychain loop from install.sh check, keeps both originals
# in a backup, and restarts the new job. It never reads a Keychain value and never deletes an item.
# Env: TODAY=YYYY-MM-DD overrides today's date (for the mock).

RT_SERVICE="openbot-dispatcher"
RT_NOT_BEFORE="2026-12-23"
RT_CONFIG="$NEWD/config.json"
RT_INSTALL="$NEWD/install.sh"
# The two exact lines of the Keychain loop in install.sh check().
RT_LOOP_1='  echo "== keychain:"; for a in trello-key trello-token; do'
RT_LOOP_2='    security find-generic-password -s openbot-dispatcher -a "$a" >/dev/null 2>&1 && echo "  $a ok" || echo "  $a MISSING"; done'
# Set while files are edited and the job has not yet been restarted; the next run finishes the restart.
RT_PENDING="$CF_SUPPORT/retire-trello-restart-pending"
RT_LOCK_DIR=""
rt_backup=""
# Every file this run creates starts private; the edited files get their original mode before the rename.
rt_old_umask="$(umask)"
umask 077

rt_fail() {
  echo "retire-trello: $*" >&2
  exit 1
}

# Config helper. "plan" prints <keychain count> <store.kind>; "strip" writes the text with the one
# top-level "keychain" member cut out, leaving every other byte as it was (big numbers included).
RT_CONFIG_JS='
const fs = require("fs");
const [mode, file, outFile] = process.argv.slice(1);
const src = fs.readFileSync(file, "utf8");
const obj = JSON.parse(src);
if (!obj || typeof obj !== "object" || Array.isArray(obj)) throw new Error("config.json is not a JSON object");

// Finds the top-level members of the object as text spans.
function members(text) {
  let i = 0;
  const n = text.length;
  const ws = () => { while (i < n && /\s/.test(text[i])) i++; };
  const str = () => {
    const s = i++;
    while (i < n) {
      if (text[i] === "\\") { i += 2; continue; }
      if (text[i++] === "\"") return text.slice(s, i);
    }
    throw new Error("unterminated string");
  };
  const value = () => {
    ws();
    if (text[i] === "\"") { str(); return; }
    if (text[i] === "{" || text[i] === "[") {
      let depth = 0;
      while (i < n) {
        const c = text[i];
        if (c === "\"") { str(); continue; }
        if (c === "{" || c === "[") depth++;
        else if (c === "}" || c === "]") { depth--; if (depth === 0) { i++; return; } }
        i++;
      }
      throw new Error("unterminated value");
    }
    while (i < n && !/[\s,}\]]/.test(text[i])) i++;
  };
  const out = [];
  ws();
  if (text[i++] !== "{") throw new Error("expected {");
  ws();
  if (text[i] === "}") return out;
  for (;;) {
    ws();
    const start = i;
    const key = JSON.parse(str());
    ws();
    if (text[i++] !== ":") throw new Error("expected :");
    value();
    out.push({ key, start, end: i });
    ws();
    if (text[i] === ",") { i++; continue; }
    if (text[i] === "}") return out;
    throw new Error("expected , or }");
  }
}

const ms = members(src);
const hits = ms.map((m, idx) => ({ m, idx })).filter((h) => h.m.key === "keychain");
if (mode === "plan") {
  // Compared here, exactly: bash would drop a trailing newline from "cherry\n".
  const kind = obj.store ? obj.store.kind : undefined;
  process.stdout.write(`${hits.length} ${kind === "cherry" ? "cherry" : JSON.stringify(kind ?? null)}`);
  process.exit(0);
}
if (hits.length !== 1) throw new Error(`expected one keychain member, found ${hits.length}`);
const { m, idx } = hits[0];
let out;
if (idx > 0) out = src.slice(0, ms[idx - 1].end) + src.slice(m.end);
else if (ms.length > 1) out = src.slice(0, m.start) + src.slice(ms[1].start);
else out = src.slice(0, m.start) + src.slice(m.end);
// The cut must leave the same object minus keychain.
const want = JSON.parse(src);
delete want.keychain;
if (JSON.stringify(JSON.parse(out)) !== JSON.stringify(want)) throw new Error("cut changed more than keychain");
fs.writeFileSync(outFile, out);
'

# Same lock as apply (key from OLDD, CF_SUPPORT and the domain), so apply, undo and retire-trello
# never touch the same dispatcher at once.
rt_acquire_lock() {
  local key lock_dir recover_dir holder_pid acquired=0
  key="$(node -e '
    const fs = require("fs");
    const path = require("path");
    const crypto = require("crypto");
    const canonParent = (p) => {
      const abs = path.resolve(p);
      const dir = path.dirname(abs);
      const base = path.basename(abs);
      let realDir = dir;
      try { realDir = fs.realpathSync(dir); } catch {}
      return path.join(realDir, base);
    };
    const [oldd, cfSupport, domain] = process.argv.slice(1);
    const id = [canonParent(oldd), canonParent(cfSupport), domain].join("\0");
    process.stdout.write(crypto.createHash("sha256").update(id).digest("hex").slice(0, 24));
  ' "$OLDD" "$CF_SUPPORT" "$DOMAIN")" || return 1
  lock_dir="/tmp/remove-openbot-apply-${key}.lock"
  recover_dir="${lock_dir}.recover"
  if mkdir "$lock_dir" 2>/dev/null; then
    # A lock with no pid would block every later run, so drop it if the pid cannot be written.
    rt_write_lock_pid "$lock_dir" || { rm -rf "$lock_dir" 2>/dev/null || true; return 1; }
    RT_LOCK_DIR="$lock_dir"
    return 0
  fi
  # A lock left by a dead process is taken over under the same .recover mutex apply uses. The pid is
  # written before the mutex is released, so no other run can read the dead pid and remove our lock.
  mkdir "$recover_dir" 2>/dev/null || return 1
  holder_pid="$(tr -d '[:space:]' < "$lock_dir/pid" 2>/dev/null || true)"
  if [[ "$holder_pid" =~ ^[1-9][0-9]*$ ]] && ! kill -0 "$holder_pid" 2>/dev/null; then
    rm -rf "$lock_dir" 2>/dev/null || true
    if mkdir "$lock_dir" 2>/dev/null; then
      if rt_write_lock_pid "$lock_dir"; then
        acquired=1
      else
        rm -rf "$lock_dir" 2>/dev/null || true
      fi
    fi
  fi
  rmdir "$recover_dir" 2>/dev/null || true
  [ "$acquired" -eq 1 ] || return 1
  RT_LOCK_DIR="$lock_dir"
}

rt_write_lock_pid() {
  local tmp="$1/.pid.$$"
  if printf '%s\n' "$$" > "$tmp" 2>/dev/null && mv "$tmp" "$1/pid" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

rt_release_lock() {
  if [ -n "$RT_LOCK_DIR" ] && [ "$(tr -d '[:space:]' < "$RT_LOCK_DIR/pid" 2>/dev/null || true)" = "$$" ]; then
    rm -rf "$RT_LOCK_DIR" 2>/dev/null || true
  fi
}

# 1. Date gate: TODAY must be a real calendar day.
rt_today="${TODAY:-$(date +%Y-%m-%d)}"
node -e '
  const s = process.argv[1];
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s);
  if (!m) process.exit(1);
  const [y, mo, d] = [Number(m[1]), Number(m[2]), Number(m[3])];
  const t = new Date(Date.UTC(y, mo - 1, d));
  process.exit(t.getUTCFullYear() === y && t.getUTCMonth() === mo - 1 && t.getUTCDate() === d ? 0 : 1);
' "$rt_today" || rt_fail "TODAY must be a real date as YYYY-MM-DD, got '$rt_today'; nothing changed"
# String compare works because both sides are valid YYYY-MM-DD.
if [[ "$rt_today" < "$RT_NOT_BEFORE" ]]; then
  rt_fail "too early: retire-trello runs on or after $RT_NOT_BEFORE (today is $rt_today); nothing changed"
fi

# 2. Everything from the checks to the restart runs under the lock.
rt_acquire_lock || rt_fail "another remove-openbot apply, undo or retire-trello is running on this dispatcher; nothing changed"
# Keep the script's exit status: the trap must never turn a failure into 0.
trap 'rt_exit=$?; rt_release_lock; exit $rt_exit' EXIT

# 3. Only on a moved dispatcher.
# Read status in full first: head would close the pipe early and pipefail would stop the script.
rt_status="$(source "$KIT/lib/status.sh")"
rt_status="${rt_status%%$'\n'*}"
[ "$rt_status" = "ON" ] || rt_fail "status must be ON, got '$rt_status'; run apply first; nothing changed"
[ -d "$NEWD" ] && [ ! -L "$NEWD" ] || rt_fail "$NEWD is not a real folder; nothing changed"
[ -f "$RT_CONFIG" ] && [ ! -L "$RT_CONFIG" ] || rt_fail "$RT_CONFIG is missing or a symlink; nothing changed"
[ -f "$RT_INSTALL" ] && [ ! -L "$RT_INSTALL" ] || rt_fail "$RT_INSTALL is missing or a symlink; nothing changed"

# 4. The dispatcher must already run on the cherry store, or it still needs the Keychain.
rt_plan="$(node -e "$RT_CONFIG_JS" plan "$RT_CONFIG")" || rt_fail "cannot parse $RT_CONFIG; nothing changed"
rt_keychain_count="${rt_plan%% *}"
rt_kind="${rt_plan#* }"
[ "$rt_kind" = "cherry" ] || rt_fail "config.json store.kind must be \"cherry\", got $rt_kind; the dispatcher still reads the Keychain; nothing changed"
case "$rt_keychain_count" in
  0|1) ;;
  *) rt_fail "$RT_CONFIG has keychain $rt_keychain_count times (expected at most once); fix it by hand; nothing changed" ;;
esac

# 5. The owner deletes the items by hand first. Look them up by attribute only: no -w, no -g, no value.
rt_present=()
for rt_account in trello-key trello-token; do
  rt_rc=0
  security find-generic-password -s "$RT_SERVICE" -a "$rt_account" >/dev/null 2>&1 || rt_rc=$?
  case "$rt_rc" in
    0) rt_present+=("$rt_account") ;;
    44) ;;
    *) rt_fail "security find-generic-password -s $RT_SERVICE -a $rt_account exited $rt_rc (expected 0 or 44); nothing changed" ;;
  esac
done
if [ "${#rt_present[@]}" -gt 0 ]; then
  {
    echo "retire-trello: the Keychain still has ${rt_present[*]} for service $RT_SERVICE; nothing changed."
    echo "Delete them by hand first, then run retire-trello again:"
    for rt_account in "${rt_present[@]}"; do
      echo "  security delete-generic-password -s $RT_SERVICE -a $rt_account"
    done
  } >&2
  exit 1
fi

# 6. Work out what is left to change in install.sh, before touching anything.
rt_loop_count="$(node -e '
  const [file, l1, l2] = process.argv.slice(1);
  const lines = require("fs").readFileSync(file, "utf8").split("\n");
  let n = 0;
  for (let i = 0; i + 1 < lines.length; i++) if (lines[i] === l1 && lines[i + 1] === l2) n++;
  process.stdout.write(String(n));
' "$RT_INSTALL" "$RT_LOOP_1" "$RT_LOOP_2")" || rt_fail "cannot read $RT_INSTALL; nothing changed"

case "$rt_loop_count" in
  0)
    if grep -qE '(^|[^[:alnum:]_-])security[[:space:]]' "$RT_INSTALL"; then
      rt_fail "$RT_INSTALL calls security, but not in the expected Keychain loop; fix it by hand; nothing changed"
    fi
    ;;
  1) ;;
  *) rt_fail "$RT_INSTALL has the Keychain loop $rt_loop_count times (expected once); nothing changed" ;;
esac

# Nothing left to edit. A run that edited the files but did not restart the job left RT_PENDING;
# finish that restart before calling it done.
if [ "$rt_keychain_count" = "0" ] && [ "$rt_loop_count" = "0" ]; then
  if [ -e "$RT_PENDING" ]; then
    umask "$rt_old_umask"
    "$LAUNCHCTL" kickstart -k "$DOMAIN/$NEW_LABEL" \
      || rt_fail "files are already retired, but the pending 'launchctl kickstart -k $DOMAIN/$NEW_LABEL' failed again; run retire-trello again"
    rm -f "$RT_PENDING" || rt_fail "restarted $NEW_LABEL, but could not remove $RT_PENDING"
    echo "retire-trello: already retired; finished the pending restart of $NEW_LABEL"
    exit 0
  fi
  echo "retire-trello: already retired: config.json has no keychain and install.sh has no Keychain loop; nothing changed"
  exit 0
fi

# 7. Back up both originals and check the copies before writing.
mkdir -p "$CF_SUPPORT/backups" || rt_fail "cannot create $CF_SUPPORT/backups; nothing changed"
rt_stamp="$(date +%Y%m%d-%H%M%S)"
rt_backup="$CF_SUPPORT/backups/retire-trello-$rt_stamp"
rt_n=1
while [ -e "$rt_backup" ]; do
  rt_backup="$CF_SUPPORT/backups/retire-trello-$rt_stamp-$rt_n"
  rt_n=$((rt_n + 1))
done
mkdir "$rt_backup" || rt_fail "cannot create $rt_backup; nothing changed"
cp -p "$RT_CONFIG" "$rt_backup/config.json" && cmp -s "$RT_CONFIG" "$rt_backup/config.json" \
  || rt_fail "backup of config.json failed; nothing changed"
cp -p "$RT_INSTALL" "$rt_backup/install.sh" && cmp -s "$RT_INSTALL" "$rt_backup/install.sh" \
  || rt_fail "backup of install.sh failed; nothing changed"

# Builds the new text in a temp file in the same folder, keeps the mode, then renames it into place.
rt_rewrite() {
  local kind="$1" file="$2" tmp
  tmp="$(dirname "$file")/.$(basename "$file").retire-trello-$$"
  rm -f "$tmp"
  if [ "$kind" = "config" ]; then
    node -e "$RT_CONFIG_JS" strip "$file" "$tmp" || { rm -f "$tmp"; return 1; }
  else
    node -e '
      const fs = require("fs");
      const [file, out, l1, l2] = process.argv.slice(1);
      const lines = fs.readFileSync(file, "utf8").split("\n");
      const kept = [];
      for (let i = 0; i < lines.length; i++) {
        if (lines[i] === l1 && lines[i + 1] === l2) { i++; continue; }
        kept.push(lines[i]);
      }
      fs.writeFileSync(out, kept.join("\n"));
    ' "$file" "$tmp" "$RT_LOOP_1" "$RT_LOOP_2" || { rm -f "$tmp"; return 1; }
  fi
  chmod "$(node -e 'process.stdout.write((require("fs").statSync(process.argv[1]).mode & 0o7777).toString(8))' "$file")" "$tmp" \
    && mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}

# Puts back every file this run changed, then compares each with the backup and names only the
# ones that still differ. Always exits non-zero. RT_PENDING is cleared only when every file is back.
rt_changed=()
rt_rollback_fail() {
  local why="$1" name tmp mode put="" still=""
  umask 077
  for name in ${rt_changed[@]+"${rt_changed[@]}"}; do
    if ! cmp -s "$rt_backup/$name" "$NEWD/$name"; then
      tmp="$NEWD/.$name.retire-trello-restore-$$"
      mode="$(node -e 'process.stdout.write((require("fs").statSync(process.argv[1]).mode & 0o7777).toString(8))' "$rt_backup/$name" 2>/dev/null || true)"
      if cp -p "$rt_backup/$name" "$tmp" 2>/dev/null && [ -n "$mode" ] && chmod "$mode" "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$NEWD/$name" 2>/dev/null || true
      fi
      rm -f "$tmp" 2>/dev/null || true
      if cmp -s "$rt_backup/$name" "$NEWD/$name"; then put="$put $name"; else still="$still $name"; fi
    fi
  done
  if [ -z "$still" ]; then
    rm -f "$RT_PENDING" 2>/dev/null || true
    if [ -n "$put" ]; then
      rt_fail "$why; put back${put} from $rt_backup, so the dispatcher files are as before"
    fi
    rt_fail "$why; no dispatcher file was changed"
  fi
  rt_fail "$why; could NOT put back${still}: copy them by hand from $rt_backup into $NEWD, then run retire-trello again"
}

# Marks the restart as owed before the first edit, so no later run can call it done without restarting.
printf '%s\n' "$rt_backup" > "$RT_PENDING" || rt_fail "cannot write $RT_PENDING; nothing changed"

if [ "$rt_keychain_count" = "1" ]; then
  rt_rewrite config "$RT_CONFIG" || rt_rollback_fail "writing $RT_CONFIG failed"
  rt_changed+=("config.json")
fi
if [ "$rt_loop_count" = "1" ]; then
  # Recorded first: a failed rename leaves the original in place, and the restore is then a no-op.
  rt_changed+=("install.sh")
  rt_rewrite install "$RT_INSTALL" || rt_rollback_fail "writing $RT_INSTALL failed"
  bash -n "$RT_INSTALL" || rt_rollback_fail "$RT_INSTALL does not parse after the edit"
fi

# 8. Restart the new job so it reads the new config.json. If that fails, put the files back so the
# next run starts over; if they cannot all be put back, RT_PENDING stays and the next run restarts.
umask "$rt_old_umask"
# A failed kickstart -k may have stopped the job: try once to start it (exit code ignored), then put
# the files back. Every message on this path says how to recover.
rt_kickstart_failed() {
  "$LAUNCHCTL" kickstart "$DOMAIN/$NEW_LABEL" >/dev/null 2>&1 || true
  rt_rollback_fail "'launchctl kickstart -k $DOMAIN/$NEW_LABEL' failed; if the job is not running, start it with 'launchctl kickstart $DOMAIN/$NEW_LABEL' (status must be ON), then run retire-trello again"
}
"$LAUNCHCTL" kickstart -k "$DOMAIN/$NEW_LABEL" || rt_kickstart_failed

rm -f "$RT_PENDING" || rt_fail "restarted $NEW_LABEL, but could not remove $RT_PENDING; the next run only restarts again"
echo "retire-trello: removed keychain from config.json and the Keychain loop from install.sh; restarted $NEW_LABEL"
echo "originals kept in $rt_backup"
