#!/usr/bin/env bash
# Copies the test-link sample app (samples/test-link-app) into a new local git repo with one initial commit.
# Usage: scripts/make-test-link-sample.sh <folder>
# The folder must not exist or be empty. No remote is added and nothing is pushed; a hosted copy, if any, is made by
# hand later. On failure the script removes what it made: the folder it created, or the files it put in an empty one.
set -euo pipefail

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  echo "usage: scripts/make-test-link-sample.sh <folder>" >&2
  exit 2
fi

repo="$(cd "$(dirname "$0")/.." && pwd)"
app="samples/test-link-app"
target="$1"

refuse_link() {
  echo "make-test-link-sample: $1 is a symlink; the sample must hold regular files and folders only" >&2
  exit 1
}
# A linked samples/ or app folder would pull files from outside the repo, so the copy stops before anything is made.
for part in samples "$app"; do
  if [ -L "$repo/$part" ]; then
    refuse_link "$part"
  fi
done
# An unresolved merge leaves a file at stages 1-3 and no stage 0, so there is no single version to copy.
conflicted="$(git -C "$repo" ls-files -u -- "$app" | cut -f2- | sort -u)"
if [ -n "$conflicted" ]; then
  while IFS= read -r path; do
    echo "make-test-link-sample: $path has an unresolved merge conflict; resolve it and run again" >&2
  done <<< "$conflicted"
  exit 1
fi
if ! git -C "$repo" ls-files --error-unmatch -- "$app/cherry-preview.json" >/dev/null 2>&1; then
  echo "make-test-link-sample: $app/cherry-preview.json is not tracked in $repo" >&2
  exit 1
fi

made_folder=0
if [ -e "$target" ] || [ -L "$target" ]; then
  if [ ! -d "$target" ] || [ -L "$target" ]; then
    echo "make-test-link-sample: $target exists and is not a folder" >&2
    exit 1
  fi
  if [ -n "$(ls -A "$target")" ]; then
    echo "make-test-link-sample: $target is not empty; give a new or empty folder" >&2
    exit 1
  fi
else
  mkdir -p "$target"
  made_folder=1
fi
target="$(cd "$target" && pwd)"

done_ok=0
cleanup() {
  [ "$done_ok" -eq 1 ] && return
  if [ "$made_folder" -eq 1 ]; then
    rm -rf "$target"
  else
    # The folder was empty before: empty it again, dot files included.
    find "$target" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  fi
  echo "make-test-link-sample: failed; removed what was copied into $target" >&2
}
trap cleanup EXIT

# Tracked files only, written from git's own copy (the index), so nothing in the work tree is read: no untracked
# file, no unstaged edit and no link target can reach the new repo.
list="$(mktemp)"
trap 'rm -f "$list"; cleanup' EXIT
git -C "$repo" ls-files -s -z -- "$app" > "$list"
copied=0
while IFS= read -r -d '' entry; do
  meta="${entry%%$'\t'*}"
  path="${entry#*$'\t'}"
  mode="${meta%% *}"
  rest="${meta#* }"
  sha="${rest%% *}"
  stage="${rest#* }"
  # Stage 0 is the one resolved version; any other stage is a conflict (also checked before the folder is made).
  if [ "$stage" != 0 ]; then
    echo "make-test-link-sample: $path is at merge stage $stage (a conflict); resolve it and run again" >&2
    exit 1
  fi
  case "$mode" in
    100644 | 100755) ;;
    120000) refuse_link "$path" ;;
    *)
      echo "make-test-link-sample: $path has git mode $mode; the sample must hold regular files only" >&2
      exit 1
      ;;
  esac
  # A file or folder swapped for a link in the work tree is refused too, so the person sees it.
  cur="$repo/$path"
  while [ "$cur" != "$repo/$app" ]; do
    if [ -L "$cur" ]; then
      refuse_link "${cur#"$repo"/}"
    fi
    cur="$(dirname "$cur")"
  done
  rel="${path#"$app"/}"
  mkdir -p "$target/$(dirname "$rel")"
  git -C "$repo" cat-file blob "$sha" > "$target/$rel"
  if [ "$mode" = 100755 ]; then
    chmod +x "$target/$rel"
  fi
  copied=$((copied + 1))
done < "$list"
if [ "$copied" -eq 0 ]; then
  echo "make-test-link-sample: no file found under $app" >&2
  exit 1
fi

printf '%s\n' '__pycache__/' '*.pyc' 'node_modules/' '.DS_Store' > "$target/.gitignore"

git -C "$target" init -q
git -C "$target" add -A
# Use the person's git identity when they have one; otherwise a neutral one, so the commit never fails for lack of it.
identity=()
if ! git -C "$target" var GIT_AUTHOR_IDENT >/dev/null 2>&1; then
  identity=(-c user.name="Horta do Bairro sample" -c user.email="sample@example.invalid")
fi
git -C "$target" ${identity[@]+"${identity[@]}"} commit -q -m "Horta do Bairro: test-link sample app"

if [ -n "$(git -C "$target" status --porcelain)" ]; then
  echo "make-test-link-sample: git status is not clean after the commit" >&2
  exit 1
fi
done_ok=1
echo "make-test-link-sample: $copied files in $target, 1 commit ($(git -C "$target" rev-parse --short HEAD)), no remote"
