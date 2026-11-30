#!/usr/bin/env bash
set -euo pipefail

# Purpose: move one existing site to a new hostname, for example preview to final.
# Run order: configure DNS -> dry run -> load secrets (bws-shell.sh) -> --apply.

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/validation.sh
source "$REPO_DIR/scripts/lib/validation.sh"

# Same lock as deploy.sh, so no rollout recreates containers during a switch.
DEPLOY_LOCK_FILE=/run/lock/wordpress-deploy.lock
# Traefik answers 404 until it has registered a recreated container.
ROUTE_RETRY_SECONDS=60

usage() {
  cat <<'EOF'
Usage: change-site-domain.sh <site-name> <new-hostname> [options]
  --dry-run            Check WordPress and report replacements (default).
  --apply              Back up, stage HTTPS routing, then change the domain.
  --origin-ip <IPv4>   Origin address; required with --apply.
  --wp-cli <phar>      Use a trusted local WP-CLI PHAR instead of downloading
                       the checksum-verified official 2.12.0 release.
  --help               Show this help.

Run on the Docker host. Configure target DNS manually before --apply, pause
editing, and load the site's existing <SITE>_DB_PASSWORD secret as for
site-compose.sh. No DNS, indexing, project identity, or image updates are made.
Dry runs create temporary CLI files and a lock, but do not change website data
or routing. Apply requires the repository's standard site Compose template and
holds the deploy.sh lock until it ends.
EOF
}

[[ ${1:-} != --help ]] || { usage; exit 0; }
(( $# >= 2 )) || { usage >&2; exit 1; }
SITE_NAME=$1
NEW_DOMAIN=$2
shift 2
is_valid_site_name "$SITE_NAME" || die "Invalid site name."
is_valid_domain "$NEW_DOMAIN" || die "Supply a lowercase hostname, without a URL or path."
MODE=dry-run
MODE_SET=false
ORIGIN_IP=
WP_CLI=
while (( $# )); do
  case "$1" in
    --dry-run|--apply)
      [[ $MODE_SET == false ]] || die "Choose exactly one mode."
      MODE=${1#--}; MODE_SET=true; shift ;;
    --origin-ip|--wp-cli)
      (( $# >= 2 )) || die "Missing value for $1."
      if [[ $1 == --origin-ip ]]; then ORIGIN_IP=$2; else WP_CLI=$2; fi
      shift 2 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

for command in docker curl python3 flock gzip tar sha256sum sha512sum; do
  require_command "$command"
done
require_docker_compose
if [[ -n $ORIGIN_IP ]]; then
  python3 - "$ORIGIN_IP" <<'PY' || die "--origin-ip must be an IPv4 address."
import ipaddress, sys
ipaddress.IPv4Address(sys.argv[1])
PY
fi
[[ $MODE != apply || -n $ORIGIN_IP ]] || die "--apply requires --origin-ip."

SITE_DIR="$REPO_DIR/sites/$SITE_NAME"
SITE_ENV="$SITE_DIR/.env"
[[ -f $SITE_ENV && ! -L $SITE_ENV ]] || die "Missing or symlinked site .env."
[[ -f $SITE_DIR/docker-compose.yml ]] || die "Missing site Compose file."
# Read the generated key=value format as data, never execute an environment file.
env_value() {
  local count
  count=$(grep -c "^$1=" "$SITE_ENV" || true)
  [[ $count == 1 ]] || die "Expected exactly one $1 entry in the site .env."
  sed -n "s/^$1=//p" "$SITE_ENV"
}
[[ $(env_value SITE_NAME) == "$SITE_NAME" ]] || die "Site identity mismatch."
OLD_DOMAIN=$(env_value DOMAIN)
DB_NAME=$(env_value DB_NAME)
DB_USER=$(env_value DB_USER)
WORDPRESS_TABLE_PREFIX=$(env_value WORDPRESS_TABLE_PREFIX)
is_valid_domain "$OLD_DOMAIN" || die "Invalid current domain."
is_valid_db_name "$DB_NAME" || die "Invalid database name."
is_valid_db_user "$DB_USER" || die "Invalid database user."
[[ $WORDPRESS_TABLE_PREFIX =~ ^[A-Za-z0-9_]+$ ]] || die "Invalid table prefix."
[[ $OLD_DOMAIN != "$NEW_DOMAIN" ]] || die "The site already uses that hostname."
OLD_URL="https://$OLD_DOMAIN"
NEW_URL="https://$NEW_DOMAIN"
FPM="$SITE_NAME-fpm"

umask 077
mkdir -p "$REPO_DIR/backups"
exec 9>"$REPO_DIR/backups/.domain-switch-$SITE_NAME.lock"
flock -n 9 || die "Another domain switch is running for this site."
if [[ $MODE == apply ]]; then
  exec 8>"$DEPLOY_LOCK_FILE"
  flock -n 8 || die "A deployment is running. Retry when it has finished."
fi
[[ $(docker inspect --format '{{.State.Running}}' "$FPM") == true ]] || die "PHP container is not running."
WORK=$(mktemp -d)
REMOTE_CLI="/tmp/domain-switch-${WORK##*/}.phar"
CLI_COPIED=false
STAGED=false
DB_STARTED=false
SWITCHED=false
BACKUP_DIR=
compose() {
  "$REPO_DIR/scripts/site-compose.sh" "$SITE_NAME" --env-file "$SITE_ENV" "$@"
}
cleanup() {
  local code=$?
  trap - EXIT
  set +e
  if (( code != 0 )) && [[ $STAGED == true && $DB_STARTED == false ]]; then
    echo "No URL changes started; restoring the original Nginx routing." >&2
    compose up -d --no-deps --pull never --wait --wait-timeout 60 nginx || \
      echo "Could not restore routing automatically; inspect the backup and container." >&2
  fi
  if (( code != 0 )) && [[ $DB_STARTED == true ]]; then
    if [[ $SWITCHED == true ]]; then
      echo "URL migration completed, but a final route check failed. Check Traefik, DNS" >&2
      echo "and the site first; recovery may not be needed." >&2
    else
      echo "URL migration started. Stop editing; inspect the preserved recovery files." >&2
    fi
    echo "Run scripts/deploy.sh pause now: an unhealthy site blocks updates of all sites." >&2
    printf 'Backup: %s\nRecovery commands: %s/recovery.txt\n' "$BACKUP_DIR" "$BACKUP_DIR" >&2
    echo "No database restore was attempted automatically." >&2
  fi
  if [[ $CLI_COPIED == true ]]; then docker exec "$FPM" rm -f "$REMOTE_CLI" >/dev/null; fi
  rm -rf -- "$WORK"
  exit "$code"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -z $WP_CLI ]]; then
  WP_CLI="$WORK/wp-cli.phar"
  download=https://github.com/wp-cli/wp-cli/releases/download/v2.12.0/wp-cli-2.12.0.phar
  curl --proto '=https' -fsSL --max-time 90 "$download" -o "$WP_CLI"
  curl --proto '=https' -fsSL --max-time 30 "$download.sha512" -o "$WORK/cli.sha512"
  expected=$(awk '{print $1}' "$WORK/cli.sha512")
  actual=$(sha512sum "$WP_CLI" | awk '{print $1}')
  [[ $expected == "$actual" ]] || die "WP-CLI download checksum mismatch."
fi
[[ -f $WP_CLI ]] || die "WP-CLI PHAR not found."
docker cp "$WP_CLI" "$FPM:$REMOTE_CLI"
CLI_COPIED=true
docker exec "$FPM" chmod 644 "$REMOTE_CLI"
wp() { docker exec --user 82:82 "$FPM" php "$REMOTE_CLI" --path=/var/www/html "$@"; }
[[ $(wp option get home) == "$OLD_URL" ]] || die "WordPress home disagrees with .env; resolve the mismatch first."
[[ $(wp option get siteurl) == "$OLD_URL" ]] || die "WordPress siteurl disagrees with .env; resolve the mismatch first."
[[ $(wp eval 'echo is_multisite() ? "yes" : "no";') == no ]] || die "Multisite requires a separate migration procedure."
[[ $(wp eval 'echo (defined("WP_HOME") || defined("WP_SITEURL")) ? "yes" : "no";') == no ]] || \
  die "Remove/reconcile hard-coded WP_HOME or WP_SITEURL overrides before using this script."
[[ $(wp eval 'echo DB_NAME;') == "$DB_NAME" ]] || die "WordPress database disagrees with .env."
[[ $(wp db prefix) == "$WORDPRESS_TABLE_PREFIX" ]] || die "WordPress table prefix disagrees with .env."
PAGE_COUNT=$(wp post list --post_type=page --post_status=publish --format=count)
INDEXING=$(wp option get blog_public)
printf 'Site: %s\nFrom: %s\nTo: %s\nPublished pages: %s\n' "$SITE_NAME" "$OLD_URL" "$NEW_URL" "$PAGE_COUNT"
wp search-replace "$OLD_URL" "$NEW_URL" --skip-columns=guid --dry-run --report-changed-only > "$WORK/dry-run.txt"
cat "$WORK/dry-run.txt"
# Other spellings of the old address are reported only; the operator decides.
report_variants() {
  local count
  count=$(wp search-replace "http://$OLD_DOMAIN" "http://$NEW_DOMAIN" \
    --skip-columns=guid --dry-run --precise --format=count) || return 1
  printf '  http:// links: %s\n' "$count"
  count=$(wp search-replace "(?<!:)//${OLD_DOMAIN//./\\.}" "//$NEW_DOMAIN" \
    --skip-columns=guid --dry-run --regex --format=count) || return 1
  printf '  protocol-relative // links: %s\n' "$count"
  count=$(wp search-replace ":\\/\\/$OLD_DOMAIN" ":\\/\\/$NEW_DOMAIN" \
    --skip-columns=guid --dry-run --precise --format=count) || return 1
  printf '  JSON-escaped links: %s\n' "$count"
}
echo "Not changed by this script (cells with other spellings of $OLD_DOMAIN):"
report_variants | tee "$WORK/variants.txt"
if [[ $MODE == dry-run ]]; then
  echo "Dry run complete. No website data or routing changed."
  echo "Apply stages a second router and requires target DNS and trusted HTTPS to reach this origin."
  exit 0
fi

SECRET_PREFIX=${SITE_NAME^^}
SECRET_PREFIX=${SECRET_PREFIX//-/_}
SECRET_NAME="${SECRET_PREFIX}_DB_PASSWORD"
DB_PASSWORD=${!SECRET_NAME:-}
is_valid_password "$DB_PASSWORD" || die "Load $SECRET_NAME before --apply."
# Prevent unrelated exported variables from overriding generated Compose values.
export SITE_NAME DB_NAME DB_USER WORDPRESS_TABLE_PREFIX DB_PASSWORD
export DOMAIN="$OLD_DOMAIN"
# site-compose.sh includes the site's compose.override.yml, like every up below.
compose config --quiet
nginx_image=$(compose config --format json | \
  python3 -c 'import json,sys; print(json.load(sys.stdin)["services"]["nginx"]["image"])')
running_image=$(docker inspect --format '{{.Image}}' "$SITE_NAME-nginx")
configured_image=$(docker image inspect --format '{{.Id}}' "$nginx_image")
[[ $running_image == "$configured_image" ]] || \
  die "Compose would change the Nginx image. Reconcile that update separately before switching domains."

BACKUP_DIR=$(mktemp -d "$REPO_DIR/backups/domain-switch-$SITE_NAME-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
cp "$SITE_ENV" "$BACKUP_DIR/site.env"
cp "$SITE_DIR/docker-compose.yml" "$BACKUP_DIR/docker-compose.yml"
if [[ -f $SITE_DIR/compose.override.yml ]]; then
  cp "$SITE_DIR/compose.override.yml" "$BACKUP_DIR/compose.override.yml"
fi
cp "$WP_CLI" "$BACKUP_DIR/wp-cli.phar"
cp "$WORK/dry-run.txt" "$BACKUP_DIR/dry-run.txt"
cp "$WORK/variants.txt" "$BACKUP_DIR/variants.txt"
printf '%s\n' "$PAGE_COUNT" > "$BACKUP_DIR/page-count.before"
printf '%s\n' "$INDEXING" > "$BACKUP_DIR/indexing.before"
docker exec mariadb sh -eu -c '
  password=$(cat /run/secrets/mariadb_root_password)
  export MYSQL_PWD="$password"
  exec mariadb-dump -uroot --single-transaction --quick --skip-lock-tables --databases "$1"
' sh "$DB_NAME" | gzip > "$BACKUP_DIR/database.sql.gz"
gzip -t "$BACKUP_DIR/database.sql.gz"
docker exec "$FPM" tar -czf - -C /var/www/html . > "$BACKUP_DIR/wordpress-files.tar.gz"
tar -tzf "$BACKUP_DIR/wordpress-files.tar.gz" >/dev/null
(cd "$BACKUP_DIR"; sha256sum database.sql.gz wordpress-files.tar.gz > SHA256SUMS)

# Recovery is deliberately manual: never overwrite newer edits automatically.
{
  echo 'Stop automatic updates first, and do not run deploy.sh site: it ignores the pause.'
  printf '%q pause\n' "$REPO_DIR/scripts/deploy.sh"
  echo 'If only a final route check failed, fix routing or DNS instead of reverting.'
  echo 'Pause editing. Inspect whether URL replacement was partial before recovery.'
  echo 'The snapshot predates this switch. Restoring it discards subsequent edits.'
  printf 'docker cp %q %q\n' "$BACKUP_DIR/wp-cli.phar" "$FPM:$REMOTE_CLI"
  printf 'docker exec --user 82:82 %q php %q --path=/var/www/html search-replace %q %q --skip-columns=guid --dry-run --report-changed-only\n' "$FPM" "$REMOTE_CLI" "$NEW_URL" "$OLD_URL"
  echo 'After inspecting that report, repeat the preceding command without --dry-run.'
  printf 'cp %q %q\n' "$BACKUP_DIR/site.env" "$SITE_ENV"
  printf 'unset DOMAIN\n%q %q --env-file %q up -d --no-deps --pull never --wait --wait-timeout 60 nginx\n' "$REPO_DIR/scripts/site-compose.sh" "$SITE_NAME" "$SITE_ENV"
  printf 'Then flush the WordPress cache, confirm home/siteurl are %s, and test all affected pages.\n' "$OLD_URL"
  echo 'Keep the backup; investigate any remaining mixed URLs before resuming editing.'
  echo 'When the site is healthy again, resume automatic updates:'
  printf '%q resume\n' "$REPO_DIR/scripts/deploy.sh"
} > "$BACKUP_DIR/recovery.txt"

NONCE=${WORK##*/}
STAGE="$BACKUP_DIR/stage.compose.yml"
cat > "$STAGE" <<EOF
services:
  nginx:
    labels:
      - 'traefik.http.services.$SITE_NAME-switch.loadbalancer.server.port=80'
      - 'traefik.http.routers.$SITE_NAME.service=$SITE_NAME-switch'
      - 'traefik.http.routers.$SITE_NAME-switch.rule=Host(\`$NEW_DOMAIN\`)'
      - 'traefik.http.routers.$SITE_NAME-switch.priority=10000'
      - 'traefik.http.routers.$SITE_NAME-switch.entrypoints=websecure'
      - 'traefik.http.routers.$SITE_NAME-switch.tls.certresolver=cloudflare'
      - 'traefik.http.routers.$SITE_NAME-switch.service=$SITE_NAME-switch'
      - 'traefik.http.routers.$SITE_NAME-switch.middlewares=$SITE_NAME-switch'
      - 'traefik.http.middlewares.$SITE_NAME-switch.headers.customresponseheaders.X-Domain-Switch=$NONCE'
EOF
STAGED=true
compose -f "$STAGE" up -d --no-deps --pull never --wait --wait-timeout 60 nginx
probe() {
  curl --proto '=https' -fsS --connect-timeout 5 --max-time 10 "$@" \
    -D "$WORK/headers" -o /dev/null "$NEW_URL/wp-login.php?domain-switch=$NONCE" && \
    tr -d '\r' < "$WORK/headers" | grep -iqx "x-domain-switch: $NONCE"
}
wait_for() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    (( SECONDS < deadline )) || return 1
    sleep 3
  done
}
origin_login_ok() {
  curl --proto '=https' -fsS --connect-timeout 5 --max-time 20 \
    --resolve "$NEW_DOMAIN:443:$ORIGIN_IP" -o /dev/null "$NEW_URL/wp-login.php"
}
public_home_ok() {
  local status
  status=$(curl --proto '=https' -fsS --connect-timeout 5 --max-time 20 \
    -o /dev/null -w '%{http_code}' "$NEW_URL/") && [[ $status == 200 ]]
}
echo "Waiting for the target origin certificate and route (up to 120 seconds)..."
deadline=$((SECONDS + 120))
until probe --resolve "$NEW_DOMAIN:443:$ORIGIN_IP" 2>"$WORK/tls-error"; do
  (( SECONDS < deadline )) || die "Target origin TLS/route failed. Check DNS-01 permissions and Traefik logs."
  sleep 3
done
probe || die "Public DNS does not reach the staged route, or an access policy blocks the check."

DB_STARTED=true
wp search-replace "$OLD_URL" "$NEW_URL" --skip-columns=guid --report-changed-only
wp cache flush
[[ $(wp option get home) == "$NEW_URL" && $(wp option get siteurl) == "$NEW_URL" ]] || die "WordPress URL verification failed."
python3 - "$SITE_ENV" "$OLD_DOMAIN" "$NEW_DOMAIN" <<'PY'
from pathlib import Path
import sys
p=Path(sys.argv[1]); old='DOMAIN='+sys.argv[2]; new='DOMAIN='+sys.argv[3]
s=p.read_text()
assert s.splitlines().count(old)==1, 'DOMAIN changed during migration'
p.write_text(''.join(new+line[len(old):] if line.rstrip('\r\n')==old else line for line in s.splitlines(keepends=True)))
p.chmod(0o600)
PY
export DOMAIN="$NEW_DOMAIN"
# Keep staging active until the new runtime configuration is healthy.
compose -f "$STAGE" up -d --no-deps --pull never --wait --wait-timeout 60 nginx
[[ $(wp post list --post_type=page --post_status=publish --format=count) == "$PAGE_COUNT" ]] || die "Published page count changed."
[[ $(wp option get blog_public) == "$INDEXING" ]] || die "Indexing setting changed."
remaining=$(wp search-replace "$OLD_URL" "$NEW_URL" --skip-columns=guid --dry-run --format=count)
[[ $remaining == 0 ]] || die "Old URL occurrences remain; review the backup and dry run."
wait_for "$ROUTE_RETRY_SECONDS" probe || die "Staged route stopped responding after URL migration."
compose up -d --no-deps --pull never --wait --wait-timeout 60 nginx
STAGED=false
SWITCHED=true
wait_for "$ROUTE_RETRY_SECONDS" origin_login_ok || die "The new login page does not respond at the origin."
wait_for "$ROUTE_RETRY_SECONDS" public_home_ok || die "The new homepage did not return HTTP 200."
echo "Other spellings of $OLD_DOMAIN that remain (cells):"
report_variants || echo "  Could not check; review them manually." >&2
printf '\nSwitched %s to %s\nVerified backup: %s\n' "$SITE_NAME" "$NEW_URL" "$BACKUP_DIR"
printf 'Recovery reference: %s/recovery.txt\n' "$BACKUP_DIR"
echo "Review the menu, timetable, mobile pages, login, redirects and mail before declaring launch complete."
echo "DNS and indexing were not changed. Reissue/reconnect hostname-bound MCP credentials if needed."
echo "Copy the backup off this host. Remove obsolete hosts overrides; decide www/redirect handling separately."
