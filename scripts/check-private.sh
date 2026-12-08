#!/usr/bin/env bash
# Fails if a tracked file contains a word from .private-words (one per line, not tracked).
set -euo pipefail
cd "$(dirname "$0")/.."
[ -s .private-words ] || { echo "No .private-words file: list client names, account numbers and real card ids there, one per line."; exit 2; }
if git grep -nIiwF -f .private-words; then echo "Private data found"; exit 1; fi
echo "No private data found"
