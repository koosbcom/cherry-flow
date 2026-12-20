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

rt_fail() {
  echo "retire-trello: $*" >&2
  exit 1
}

# 1. Date gate. String compare works because both sides are YYYY-MM-DD.
rt_today="${TODAY:-$(date +%Y-%m-%d)}"
[[ "$rt_today" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || rt_fail "TODAY must be YYYY-MM-DD, got '$rt_today'"
if [[ "$rt_today" < "$RT_NOT_BEFORE" ]]; then
  rt_fail "too early: retire-trello runs on or after $RT_NOT_BEFORE (today is $rt_today); nothing changed"
fi

# 2. Only on a moved dispatcher.
# Read status in full first: head would close the pipe early and pipefail would stop the script.
rt_status="$(source "$KIT/lib/status.sh")"
rt_status="${rt_status%%$'\n'*}"
[ "$rt_status" = "ON" ] || rt_fail "status must be ON, got '$rt_status'; run apply first; nothing changed"
[ -d "$NEWD" ] && [ ! -L "$NEWD" ] || rt_fail "$NEWD is not a real folder; nothing changed"
[ -f "$RT_CONFIG" ] && [ ! -L "$RT_CONFIG" ] || rt_fail "$RT_CONFIG is missing or a symlink; nothing changed"
[ -f "$RT_INSTALL" ] && [ ! -L "$RT_INSTALL" ] || rt_fail "$RT_INSTALL is missing or a symlink; nothing changed"

# 3. The owner deletes the items by hand first. Look them up by attribute only: no -w, no -g, no value.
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

# 4. Work out what is left to change, before touching anything.
rt_config_has_keychain="$(node -e '
  const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  process.stdout.write(c && typeof c === "object" && Object.prototype.hasOwnProperty.call(c, "keychain") ? "1" : "0");
' "$RT_CONFIG")" || rt_fail "cannot parse $RT_CONFIG; nothing changed"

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

if [ "$rt_config_has_keychain" = "0" ] && [ "$rt_loop_count" = "0" ]; then
  echo "retire-trello: already retired: config.json has no keychain and install.sh has no Keychain loop; nothing changed"
  exit 0
fi

# 5. Back up both originals and check the copies before writing.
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

# Writes a file through a temp file in the same folder, keeps the mode, then renames it into place.
rt_rewrite() {
  node -e '
    const fs = require("fs");
    const path = require("path");
    const [mode, file, l1, l2] = process.argv.slice(1);
    const src = fs.readFileSync(file, "utf8");
    let out;
    if (mode === "config") {
      const c = JSON.parse(src);
      delete c.keychain;
      out = JSON.stringify(c, null, 2) + (src.endsWith("\n") ? "\n" : "");
    } else {
      const lines = src.split("\n");
      const kept = [];
      for (let i = 0; i < lines.length; i++) {
        if (lines[i] === l1 && lines[i + 1] === l2) { i++; continue; }
        kept.push(lines[i]);
      }
      out = kept.join("\n");
    }
    const st = fs.statSync(file);
    const tmp = path.join(path.dirname(file), `.${path.basename(file)}.retire-trello-${process.pid}`);
    try {
      fs.writeFileSync(tmp, out, { mode: st.mode & 0o7777 });
      fs.chmodSync(tmp, st.mode & 0o7777);
      fs.renameSync(tmp, file);
    } catch (e) {
      try { fs.unlinkSync(tmp); } catch {}
      throw e;
    }
  ' "$1" "$2" "$RT_LOOP_1" "$RT_LOOP_2"
}

# Puts back an original from the backup (same temp + rename) when a later write fails.
rt_restore() {
  local name="$1" tmp
  tmp="$NEWD/.$name.retire-trello-restore-$$"
  cp -p "$rt_backup/$name" "$tmp" && mv -f "$tmp" "$NEWD/$name"
}

if [ "$rt_config_has_keychain" = "1" ]; then
  rt_rewrite config "$RT_CONFIG" || rt_fail "writing $RT_CONFIG failed; the original is in $rt_backup"
fi
if [ "$rt_loop_count" = "1" ]; then
  if ! rt_rewrite install "$RT_INSTALL"; then
    rt_restore config.json || true
    rt_fail "writing $RT_INSTALL failed; config.json was put back; the originals are in $rt_backup"
  fi
  bash -n "$RT_INSTALL" || {
    rt_restore config.json || true
    rt_restore install.sh || true
    rt_fail "$RT_INSTALL does not parse after the edit; both files were put back from $rt_backup"
  }
fi

# 6. Restart the new job so it reads the new config.json.
"$LAUNCHCTL" kickstart -k "$DOMAIN/$NEW_LABEL" \
  || rt_fail "files changed, but 'launchctl kickstart -k $DOMAIN/$NEW_LABEL' failed; originals are in $rt_backup"

echo "retire-trello: removed keychain from config.json and the Keychain loop from install.sh; restarted $NEW_LABEL"
echo "originals kept in $rt_backup"
