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

if [ ! -f "$repo/$app/cherry-preview.json" ]; then
  echo "make-test-link-sample: $repo/$app/cherry-preview.json is missing" >&2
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

# Tracked files only, so local scratch files, caches and stray links stay behind.
list="$(mktemp)"
trap 'rm -f "$list"; cleanup' EXIT
git -C "$repo" ls-files -z --cached -- "$app" > "$list"
app_real="$(cd "$repo/$app" && pwd -P)"
copied=0
while IFS= read -r -d '' path; do
  # A symlink could pull a file from outside the sample into the new repo, so the copy stops.
  if [ -L "$repo/$path" ]; then
    echo "make-test-link-sample: $path is a symlink; the sample must hold regular files only" >&2
    exit 1
  fi
  # A file deleted in the work tree but still in the index is skipped.
  [ -f "$repo/$path" ] || continue
  parent_real="$(cd "$(dirname "$repo/$path")" && pwd -P)"
  case "$parent_real/" in
    "$app_real"/*) ;;
    *)
      echo "make-test-link-sample: $path resolves outside $app" >&2
      exit 1
      ;;
  esac
  rel="${path#"$app"/}"
  mkdir -p "$target/$(dirname "$rel")"
  cp -p "$repo/$path" "$target/$rel"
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
