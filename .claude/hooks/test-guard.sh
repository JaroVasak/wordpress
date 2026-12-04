#!/usr/bin/env bash

# Purpose: test the Claude Code hooks in .claude/hooks with fixed inputs.
# Run order: standalone, and from scripts/validate.sh. Needs jq.

# shellcheck disable=SC2016 # jq filters and literal test commands, not shell
set -euo pipefail

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
failures=0

# The guard skips itself in GitHub Actions; test it as a local session.
run_guard() {
  env -u GITHUB_ACTIONS bash "$HOOK_DIR/guard.sh"
}

expect() {
  local want="$1" input="$2" label="$3" got
  if run_guard <<<"$input" >/dev/null 2>&1; then got=allow; else got=block; fi
  if [[ "$got" != "$want" ]]; then
    printf 'FAIL: expected %s, got %s: %s\n' "$want" "$got" "$label" >&2
    failures=$((failures + 1))
  fi
}

bash_case() {
  expect "$1" "$(jq -nc --arg c "$2" '{tool_name: "Bash", tool_input: {command: $c}}')" "$2"
}

path_case() {
  expect "$1" "$(jq -nc --arg t "$2" --arg p "$3" '{tool_name: $t, tool_input: {file_path: $p}}')" "$2 $3"
}

# Dangerous Bash commands.
for cmd in \
  'terraform apply' \
  'terraform -chdir=infra apply -auto-approve' \
  'mise exec -- terraform -chdir=infra destroy' \
  'env terraform apply' \
  'bash -c "terraform apply"' \
  'cd infra && tofu destroy' \
  'terragrunt apply' \
  'terraform -chdir=infra state pull' \
  'git push --force' \
  'git push -f origin main' \
  'git push --force-with-lease' \
  'git push origin +main' \
  'git -C /opt/wordpress push --force' \
  'git reset --hard origin/main' \
  'git clean -fdx' \
  'rm -rf sites' \
  'rm -r backups' \
  'rm -f -R backups' \
  'rm --recursive backups' \
  'sudo rm -fr /opt/wordpress' \
  'find . -name "*.bak" -delete' \
  'printenv' \
  'env' \
  'printenv HCLOUD_TOKEN' \
  'echo "$CF_DNS_API_TOKEN"' \
  'echo ${MYSQL_ROOT_PASSWORD}' \
  'cat shared/traefik/acme.json' \
  'jq . shared/traefik/acme.json' \
  'cat ~/.claude/.credentials.json' \
  'cat infra/terraform.tfstate' \
  'cat infra/prod.tfvars' \
  'cat ~/.kube/config'; do
  bash_case block "$cmd"
done

# Normal Bash commands that must still run.
for cmd in \
  'terraform -chdir=infra plan' \
  'terraform -chdir=infra validate' \
  'mise exec -- terraform -chdir=infra fmt -check -recursive' \
  'git push --set-upstream origin HEAD' \
  'git status -sb' \
  'git diff --check' \
  'rm -f /tmp/file.txt' \
  'rm notes-from-review.txt' \
  'find . -name "*.sh"' \
  'set -euo pipefail' \
  'env FOO=bar ./scripts/validate.sh' \
  'cp .env.example .env' \
  'cat infra/terraform.tfvars.example' \
  'ssh -i ~/.ssh/example_key root@203.0.113.10' \
  'grep -rn DB_PASSWORD scripts' \
  './scripts/validate.sh'; do
  bash_case allow "$cmd"
done

# File tools.
path_case block Read /opt/wordpress/shared/traefik/acme.json
path_case block Read /home/user/.claude/.credentials.json
path_case block Read /home/user/wordpress/infra/terraform.tfstate.backup
path_case block Edit /home/user/wordpress/infra/prod.tfvars
path_case block Read /home/user/.ssh/example_key
path_case block Read /home/user/.ssh/id_ed25519
path_case allow Read /home/user/.ssh/example_key.pub
path_case allow Read /home/user/.ssh/known_hosts
path_case allow Read /home/user/wordpress/infra/terraform.tfvars.example
path_case allow Read /home/user/wordpress/scripts/deploy.sh
path_case allow Write /home/user/wordpress/local/.env

# WordPress MCP write tools ask for approval; read tools pass silently.
for tool in mcp__site__wp_update_post mcp__site__wp_delete_media mcp__site__wp_cli_run mcp__site__wp_rest_write; do
  out=$(run_guard <<<"$(jq -nc --arg t "$tool" '{tool_name: $t, tool_input: {}}')")
  if [[ "$(jq -r '.hookSpecificOutput.permissionDecision // ""' <<<"$out")" != "ask" ]]; then
    printf 'FAIL: expected ask for %s\n' "$tool" >&2
    failures=$((failures + 1))
  fi
done
for tool in mcp__site__wp_get_post mcp__site__wp_list_plugins mcp__site__wp_rest_read mcp__site__wp_send_feedback; do
  out=$(run_guard <<<"$(jq -nc --arg t "$tool" '{tool_name: $t, tool_input: {}}')")
  if [[ -n "$out" ]]; then
    printf 'FAIL: expected no decision for %s\n' "$tool" >&2
    failures=$((failures + 1))
  fi
done

# The guard must fail closed on input it cannot parse.
expect block 'not json' 'invalid JSON input'

# lint-shell.sh blocks a broken script and passes a clean one.
REPO_DIR="$(cd "$HOOK_DIR/../.." && pwd)"
tmp=$(mktemp -d "$REPO_DIR/.claude/hooks/test.XXXXXX")
trap 'rm -f "$tmp"/*.sh; rmdir "$tmp"' EXIT
printf '#!/usr/bin/env bash\nif true; then\n' >"$tmp/broken.sh"
printf '#!/usr/bin/env bash\necho ok\n' >"$tmp/clean.sh"
lint() {
  jq -nc --arg p "$1" '{tool_name: "Write", tool_input: {file_path: $p}}' \
    | bash "$HOOK_DIR/lint-shell.sh" >/dev/null 2>&1
}
if lint "$tmp/broken.sh"; then
  echo "FAIL: lint-shell.sh passed a broken script" >&2
  failures=$((failures + 1))
fi
if ! lint "$tmp/clean.sh"; then
  echo "FAIL: lint-shell.sh blocked a clean script" >&2
  failures=$((failures + 1))
fi

if ((failures > 0)); then
  printf '%d hook test(s) failed.\n' "$failures" >&2
  exit 1
fi
echo "All hook tests passed."
