#!/usr/bin/env bash

# Purpose: Claude Code PostToolUse check for edited shell scripts in this repo:
# bash -n, ShellCheck (when installed) and trailing whitespace.
# Run order: Claude Code calls it after each Edit/Write (see
# .claude/settings.json). Exit 2 sends the findings back to Claude.
# The full check stays ./scripts/validate.sh.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

command -v jq >/dev/null 2>&1 || exit 0

file=$(jq -r '.tool_input.file_path // ""')
[[ -n "$file" && -f "$file" ]] || exit 0
case "$file" in
  "$REPO_DIR"/*) ;;
  *) exit 0 ;;
esac
if [[ "$file" != *.sh ]] && ! head -n 1 "$file" | grep -Eq '^#!.*\b(ba)?sh\b'; then
  exit 0
fi

findings=""
if ! out=$(bash -n "$file" 2>&1); then
  findings+="bash -n:"$'\n'"$out"$'\n'
fi
if command -v shellcheck >/dev/null 2>&1; then
  if ! out=$(shellcheck -P "$REPO_DIR" "$file" 2>&1); then
    findings+="ShellCheck:"$'\n'"$out"$'\n'
  fi
else
  echo "lint-shell.sh: shellcheck is not installed; only bash -n ran." >&2
fi
if out=$(grep -nE '[[:space:]]+$' "$file"); then
  findings+="Trailing whitespace (line numbers):"$'\n'"$out"$'\n'
fi

if [[ -n "$findings" ]]; then
  printf 'Shell check failed for %s\n%s' "$file" "$findings" >&2
  exit 2
fi
exit 0
