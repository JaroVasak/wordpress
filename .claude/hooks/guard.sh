#!/usr/bin/env bash

# Purpose: Claude Code PreToolUse guard. It blocks Terraform/OpenTofu apply and
# destroy, force-push, hard reset, recursive delete, environment dumps and
# reads of secret files. It asks for approval before WordPress MCP write tools.
# Run order: Claude Code calls it before each matching tool call (see
# .claude/settings.json). Exit 2 blocks the call and sends stderr to Claude.
# Test: bash .claude/hooks/test-guard.sh
#
# Limits: it matches text, so a command built from variables or a script file
# can get past it. It can also block a harmless command that only contains the
# words (for example a commit message); then put the text in a file.

# shellcheck disable=SC2016 # jq filters and regex patterns, not shell
set -euo pipefail

block() {
  printf 'Blocked by .claude/hooks/guard.sh: %s\n' "$1" >&2
  exit 2
}

# The CI review job is limited to read-only tools by --allowedTools. Text in
# its review comments must not be blocked.
[[ "${GITHUB_ACTIONS:-}" == "true" ]] && exit 0

command -v jq >/dev/null 2>&1 || block "jq is not installed, so the guard cannot check this call."

input=$(cat)
tool=$(jq -r '.tool_name // ""' <<<"$input") || block "cannot parse the hook input."

SECRET_FILE='(acme\.json|\.credentials\.json|\.tfstate(\.[^/[:space:]]*)?|\.tfvars(\.json)?|/\.kube/config)'
# Private SSH keys: anything in ~/.ssh except public keys, config and known_hosts.
SSH_KEY='/\.ssh/([^/]+)$'

check_bash() {
  local cmd segments
  cmd=$(jq -r '.tool_input.command // ""' <<<"$input")
  # One line per simple command, so the patterns cannot match across them.
  segments=$(sed -E 's/(\|\||&&|;|\||\$\(|`)/\n/g' <<<"$cmd")

  match() { grep -Eq -- "$1" <<<"$segments"; }

  if match '\b(terraform|tofu|terragrunt)(\s+-\S+)*\s+(apply|destroy)\b'; then
    block "never run apply or destroy. Give the user the command and the reviewed plan."
  fi
  if match '\b(terraform|tofu)(\s+-\S+)*\s+state\s+pull\b'; then
    block "never print Terraform state."
  fi
  if match '\bgit\b.*\spush\b.*(\s--force(-with-lease)?\b|\s-[a-zA-Z]*f[a-zA-Z]*\b|\s\+\S)'; then
    block "never force-push."
  fi
  if match '\bgit\b.*\sreset\b.*\s--hard\b'; then
    block "never hard-reset. Preserve uncommitted work."
  fi
  if match '\bgit\b.*\sclean\b.*\s-[a-zA-Z]*f'; then
    block "git clean deletes untracked work. Preserve uncommitted work."
  fi
  if match '\brm\b.*\s(-[a-zA-Z]*[rR][a-zA-Z]*|--recursive)(\s|$)'; then
    block "never delete recursively. Ask the user to do it."
  fi
  if match '\bfind\b.*\s-delete\b'; then
    block "find -delete deletes recursively. Ask the user to do it."
  fi
  if match '^\s*(printenv|env|set|export\s+-p|declare\s+-x)\s*$' \
    || match '\bprintenv\s+\S*(TOKEN|PASSWORD|SECRET)' \
    || match '\$\{?[A-Z0-9_]*(TOKEN|PASSWORD|SECRET)[A-Z0-9_]*\}?' ; then
    block "never print environment variables that can hold secrets."
  fi
  # SSH keys are not checked here: ssh -i uses a key without printing it.
  if match "${SECRET_FILE}(\\s|\$|[\"'])"; then
    block "this command touches a secret file (ACME store, credentials, Terraform state or vars, kubeconfig)."
  fi
}

check_path() {
  local path
  path=$(jq -r '.tool_input.file_path // .tool_input.path // ""' <<<"$input")
  if grep -Eq -- "${SECRET_FILE}\$" <<<"$path"; then
    block "$path is a secret file. Do not read or change it."
  fi
  if [[ "$path" =~ $SSH_KEY ]] \
    && ! [[ "${BASH_REMATCH[1]}" =~ ^(.*\.pub|config|known_hosts(\.old)?|authorized_keys)$ ]]; then
    block "$path can be a private SSH key. Do not read or change it."
  fi
}

check_mcp() {
  local write_tools='__wp_(add|approve|bulk|clear|cli_run|create|delete|duplicate|edit|history_apply|regenerate|reorder|replace|reply|republish|rest_write|restore|spam|trash|unapprove|unspam|untrash|update|upload)'
  if grep -Eq -- "$write_tools" <<<"$tool"; then
    jq -n --arg tool "$tool" '{hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "ask",
      permissionDecisionReason: ("WordPress write tool " + $tool + " changes a live site.")
    }}'
  fi
}

case "$tool" in
  Bash) check_bash ;;
  Read | Edit | Write | MultiEdit | NotebookEdit | Grep) check_path ;;
  mcp__*) check_mcp ;;
esac

exit 0
