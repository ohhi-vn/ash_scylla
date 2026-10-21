#!/usr/bin/env bash
# Remove macOS AppleDouble companion files.
#
# This checkout lives on an exFAT volume. macOS stores resource forks and
# extended attributes in `._<name>` companion files there, and creates one
# next to *every* file that is written — including files created by the
# compiler, the formatter, and the test suite.
#
# Git ignores them (`.gitignore` has `._*`), but the Mix tasks glob the
# filesystem, so `mix format` and `mix compile` trip over them. This script
# removes them from the working tree.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

find "$root" \
  -name '._*' \
  -not -path "$root/deps/*" \
  -not -path "$root/_build/*" \
  -not -path "$root/.git/*" \
  -type f -delete 2>/dev/null || true

find "$root" \
  -name '._*' \
  -not -path "$root/deps/*" \
  -not -path "$root/_build/*" \
  -not -path "$root/.git/*" \
  -type d -empty -delete 2>/dev/null || true
