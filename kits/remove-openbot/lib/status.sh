# Sourced by apply.sh. Reports ON, OFF, or UNKNOWN <reason>, plus the 7-day undo deadline when a backup exists.

status_is_running() {
  local out
  out="$("$LAUNCHCTL" print "$DOMAIN/$1" 2>/dev/null)" || return 1
  printf '%s\n' "$out" | grep -q 'state = running'
}

status_resolve_dir() {
  [ -d "$1" ] || return 1
  ( cd -P "$1" 2>/dev/null && pwd -P )
}

status_gui_ok=0
"$LAUNCHCTL" print "$DOMAIN" >/dev/null 2>&1 && status_gui_ok=1

status_old_running=0
status_new_running=0
if [ "$status_gui_ok" -eq 1 ]; then
  status_is_running "$OLD_LABEL" && status_old_running=1
  status_is_running "$NEW_LABEL" && status_new_running=1
fi

status_oldd_link_to_newd=0
status_oldd_real_dir=0
if [ -L "$OLDD" ] && [ -d "$NEWD" ] && [ ! -L "$NEWD" ]; then
  status_oldd_resolved="$(status_resolve_dir "$OLDD" || true)"
  status_newd_resolved="$(status_resolve_dir "$NEWD" || true)"
  if [ -n "$status_oldd_resolved" ] && [ "$status_oldd_resolved" = "$status_newd_resolved" ]; then
    status_oldd_link_to_newd=1
  fi
elif [ -d "$OLDD" ] && [ ! -L "$OLDD" ]; then
  status_oldd_real_dir=1
fi

if [ "$status_oldd_link_to_newd" -eq 1 ] && [ "$status_new_running" -eq 1 ] && [ "$status_old_running" -eq 0 ]; then
  echo "ON"
elif [ "$status_oldd_real_dir" -eq 1 ] && [ "$status_old_running" -eq 1 ] && [ "$status_new_running" -eq 0 ]; then
  echo "OFF"
else
  if [ "$status_gui_ok" -eq 0 ]; then
    echo "UNKNOWN no GUI session ($DOMAIN unavailable)"
  elif [ "$status_old_running" -eq 1 ] && [ "$status_new_running" -eq 1 ]; then
    echo "UNKNOWN both $OLD_LABEL and $NEW_LABEL are running"
  elif [ "$status_oldd_link_to_newd" -eq 1 ] && [ "$status_new_running" -eq 0 ]; then
    echo "UNKNOWN $OLDD links to $NEWD, but $NEW_LABEL is not running"
  elif [ "$status_oldd_real_dir" -eq 1 ] && [ "$status_old_running" -eq 0 ]; then
    echo "UNKNOWN $OLDD is a real folder, but $OLD_LABEL is not running"
  elif [ ! -e "$OLDD" ] && [ ! -L "$OLDD" ]; then
    echo "UNKNOWN $OLDD does not exist"
  elif [ -L "$OLDD" ] && [ ! -e "$OLDD" ]; then
    echo "UNKNOWN $OLDD is a broken symlink to $(readlink "$OLDD")"
  elif [ -L "$OLDD" ]; then
    echo "UNKNOWN $OLDD links to $(readlink "$OLDD") (expected $NEWD)"
  else
    echo "UNKNOWN layout and launchd state do not match ON or OFF"
  fi
fi

if [ -d "$CF_SUPPORT/backups" ]; then
  newest_backup="$(find "$CF_SUPPORT/backups" -maxdepth 1 -mindepth 1 -type d -name 'remove-openbot-*' | sort | tail -n 1 || true)"
  if [ -n "$newest_backup" ]; then
    undo_until="$(node -e '
      const fs = require("fs");
      const path = require("path");
      const dir = process.argv[1];
      const base = path.basename(dir);
      const m = base.match(/^remove-openbot-(\d{4})-?(\d{2})-?(\d{2})/);
      if (m) {
        const d = new Date(Date.UTC(Number(m[1]), Number(m[2]) - 1, Number(m[3]) + 7));
        process.stdout.write(d.toISOString().slice(0, 10));
      } else {
        const st = fs.statSync(dir);
        d = new Date(st.mtimeMs + 7 * 86400 * 1000);
        const pad = (n) => String(n).padStart(2, "0");
        process.stdout.write(`${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`);
      }
    ' "$newest_backup")"
    echo "undo available until $undo_until"
  fi
fi
