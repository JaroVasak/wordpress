# Operator Commands

[Project overview](../README.md)

Executable files under `scripts/` are operator commands:

- `scripts/bws-shell.sh` starts an optional shell with Bitwarden secrets.
- `scripts/bootstrap.sh` initializes the shared infrastructure once per server.
- `scripts/new-site.sh` provisions one additional site and can be run repeatedly.
- `scripts/site-compose.sh` updates or recreates one existing site.
- `scripts/deploy.sh` applies repository changes to sites: a canary site first, the rest a day later.
- `scripts/install-deploy-timer.sh` installs the daily automatic update timer.
- `scripts/backup-site.sh` creates an on-demand database dump for one site.
- `scripts/install-backup-cron.sh` installs the daily database backup schedule.
- `scripts/validate.sh` checks scripts, Compose files, Nginx, and PHP-FPM configurations.

Files under `scripts/lib/` are sourced by the operator commands and are not run
directly.

The examples below run from the repository root. You can also change to the
`scripts/` directory and omit `scripts/` from each path. The scripts locate the
repository from their own file paths, so they work from any current directory.

## Load Bitwarden secrets

The core scripts do not depend on Bitwarden. If you use Bitwarden Secrets
Manager, install the `bws` command and run:

```bash
./scripts/bws-shell.sh
```

The helper asks for the machine access token without showing it. It then starts
a clean interactive shell with all secrets that the machine account can read.
The helper does not need a project ID when the machine account has access to
only one project. It does not save the access token or secret values in the
repository. Run the required Terraform or operator commands in that shell, and
type `exit` when finished.

See the [secret inventory and Cloudflare token setup](../shared/README.md#secret-management)
for the environment variables consumed by each command. Use the Bitwarden
Secrets Manager machine access token, not a vault password or SSH passphrase.

## Adding a new site

Before provisioning a site, add its database password to your secret manager.
Convert the site slug to uppercase, replace hyphens with underscores, and add
the `_DB_PASSWORD` suffix. For example:

```text
Site slug: example-com
Secret:    EXAMPLE_COM_DB_PASSWORD
```

Generate a separate value for every site. Each WordPress database user is
granted access only to its own database. It never uses the MariaDB root
password.

Pass a domain or HTTP/HTTPS URL:

```bash
./scripts/new-site.sh example.com
```

`www.example.com`, `https://example.com`, and `https://www.example.com/`
all create the same site at `example.com`. Uppercase is converted to lowercase;
URL paths, queries, and fragments are ignored. Credentials and ports are not
accepted. The same normalization applies to the `DOMAIN` environment variable
and interactive input. This does not add routing or a redirect for `www`.

With no argument or `DOMAIN` environment variable, the script asks for the
hostname. It derives `SITE_NAME=example-com`, `DB_NAME=example_com`, and
`DB_USER=example_com_user`. The matching secret is `EXAMPLE_COM_DB_PASSWORD`.
Dots become hyphens in the slug, and repeated hyphens are
collapsed. For long names that exceed the input limits, supply shorter resource
names explicitly.

You can still override the generated names through the environment:

```bash
SITE_NAME=example-com \
DOMAIN=example.com \
DB_NAME=example_com \
DB_USER=example_com_user \
./scripts/new-site.sh
```

The script retrieves the matching site password from the environment. It checks
for existing Docker and MariaDB resources before it copies the template,
creates the database and user, and starts the site stack.

The script waits up to two minutes for the site containers. A startup or health
failure triggers the provisioning rollback.

After successful provisioning, the script prints the command that installs the
site's daily database backup schedule.

If provisioning fails, the script removes only resources created during that
run. If rollback cannot remove a database or Docker resource, it preserves the
site directory and reports the resources that need manual cleanup.

For generated `.env` fields and template behavior, see the
[site template guide](../templates/site/README.md#generated-configuration).
After provisioning, complete the WordPress installer in the browser or migrate
the existing site. The provisioning script does not create a WordPress admin.

## Automation input rules

The setup scripts reject values that could change paths, `.env` parsing, or SQL
statements:

- Site names use lowercase letters, digits, and single hyphens. Maximum: 63 characters.
- Domains must be lowercase, contain at least one dot, and use valid DNS labels.
- Database names use letters, digits, and underscores. Maximum: 64 characters.
- Database users use letters, digits, and underscores. Maximum: 32 characters.
- Database passwords contain 16–128 characters from `A-Z`, `a-z`, `0-9`, or `._~!@%^+=,:/-`.

## Database backups

Create a compressed dump for one provisioned site:

```bash
./scripts/backup-site.sh example-com /var/backups/wordpress
```

The script reads only the database name from the site's `.env`, creates the
dump through the running MariaDB container, and keeps 14 days of matching dump
files by default. Set `BACKUP_RETENTION_DAYS` to a different positive number if
needed.

On an Ubuntu server, install the daily backup schedule after the site is
provisioned:

```bash
sudo ./scripts/install-backup-cron.sh example-com
```

The installer writes `/etc/cron.d/wordpress-db-backup-example-com`, uses
`/var/backups/wordpress` by default, and creates the site backup directory with
owner-only permissions. Re-running it replaces only that site's schedule. Pass
a different absolute backup root and retention period when needed:

```bash
sudo ./scripts/install-backup-cron.sh example-com /mnt/backups/wordpress 30
```

Without an explicit time, the installer preserves the site's existing schedule
or assigns the first free daily slot, starting at 03:00 with 15-minute spacing
in server time. It reads `/etc/cron.d/wordpress-db-backup-*` to find occupied
times; no site-count variable or manual schedule calculation is needed. Removed
schedules free their slots. Concurrent installers lock slot selection so they
cannot claim the same time. If the day has no available slot, installation fails.

The optional fourth argument overrides automatic selection when a specific
time is needed:

```bash
sudo ./scripts/install-backup-cron.sh example-com /var/backups/wordpress 14 03:15
```

Spacing the start times reduces overlap; it does not prevent overlap if a dump
runs longer than the interval.

The script backs up only the database. Back up each site's `wp-content`
separately and copy backups off the Docker host. Site `.env` files now contain
only non-secret configuration. WordPress generates authentication keys in its
persistent configuration when the container is initialized. Test a restore
before relying on the backups for recovery.

Backup times use the server timezone. Retention is based on file age,
not a fixed number of copies: after a successful backup, matching files aged
14 days or older are deleted by default. Failed backups remove the partial file
and leave older backups intact. Installing a schedule does not run a first backup.

## Container image updates

Compose files use exact application version tags. This prevents an ordinary
restart from silently moving to a newer application release. Review release
notes, update the tag in every production and local Compose file that uses the
image, and test the local stack before a production update.

Listed sites get template changes automatically; see
[automatic site updates](#automatic-site-updates). Existing WordPress core files
are persistent and must be updated through WordPress itself. MariaDB is pinned
to `12.3.3-noble` LTS; version changes require a separate database upgrade plan.

Version tags can still be changed in a container registry. Pin image digests as
well if deployments need immutable image content.

For shared-service maintenance, see [shared services](../shared/README.md#shared-service-updates).

## Automatic site updates

A daily systemd timer (06:00 Europe/Prague) applies merged template changes to
the sites listed in `sites/rollout.list`, with health checks and rollback.

```bash
sudo ./scripts/install-deploy-timer.sh            # install; optional: 05:30 UTC
```

Each run:

1. `deploy.sh fetch` fast-forwards the checkout to `origin/main`. It stops if
   the checkout is on another branch, has diverged, or has local edits.
2. `deploy.sh rollout` updates the sites whose managed files
   (`docker-compose.yml`, `nginx.conf`, `php-fpm.conf`, `uploads.ini`) differ:
   - The first listed site is the **canary** and gets the current template.
   - The other sites get the canary's version once it has run healthy for
     20 hours, so they follow one day later. At most two versions run at once.
   - Nothing changes if any listed site's home page does not answer with a
     2xx or 3xx status.

Each run that ends without an error, even if it updates no site, removes old
Docker images. It keeps every image that a container uses and the two most
recently downloaded versions of each image, so the previous version stays
available for a rollback. It does not touch containers or volumes. A paused or
failed run removes nothing.

Merges that change only docs, scripts, CI, or `infra/` restart no site.

Updating a site validates the new files (Compose, `nginx -t`, `php-fpm -t`,
including overrides), dumps the database to `/var/backups/wordpress`, recreates
the containers (15–30 s of downtime), and requests `https://<domain>/` through
Traefik after a 10-second wait for its routing to catch up. Any status other
than 2xx or 3xx within about a minute restores the previous files and blocks
that version on all sites. If the rollback fails too, the status is
`rollback-failed`.

The database password is read from the site's running PHP-FPM container
(`/run/secrets/wordpress_db_password`) and kept only in memory. No credential
that can fetch secrets is stored on the server. If the container is down, the
site is marked `manual`: run `deploy.sh site <site>` in `scripts/bws-shell.sh`.
Shared services, new sites, and password rotation stay manual.

### Adding a site to the rollout

`sites/rollout.list` holds one site per line, canary first. It stays on the
server like the rest of `sites/`:

```text
example-com
example-org
```

Before you list an existing site, run `./scripts/deploy.sh diff <site>`. The
first update removes the `-` lines, so move hand edits into
[override files](../templates/site/README.md#per-site-overrides) first.

### Commands

```bash
./scripts/deploy.sh status                # versions, schedule, last result per site
./scripts/deploy.sh diff [site]           # differences from the template
./scripts/deploy.sh site <site> [--force] # update one site to the template now
./scripts/deploy.sh pause | resume        # stop or restart the timer's work
./scripts/deploy.sh unblock               # retry blocked versions
./scripts/deploy.sh cleanup               # remove old Docker images now
journalctl -u wordpress-deploy            # logs of the automatic runs
```

`site` bypasses pause, blocks, and the canary order. A rollback leaves the site
up, so uptime monitoring does not see it; check `status` after merging.

## Changing a site's domain

`change-site-domain.sh` moves an existing site to a new hostname, for example
from a preview domain to its final one. It only reports by default; `--apply`
backs up the site, checks HTTPS on the new hostname, then replaces
`https://<old-domain>` in the database and `DOMAIN` in the site's `.env`.

```bash
./scripts/change-site-domain.sh <site> <new-hostname>   # dry run
./scripts/change-site-domain.sh <site> <new-hostname> --apply --origin-ip <IPv4>
```

`--apply` needs the site's database password in the environment and DNS for the
new hostname, and holds the `deploy.sh` lock while it runs. Links with other
spellings of the old address (`http://`, `//`, JSON-escaped) are counted but not
changed. If it fails after the URL change started, follow `recovery.txt` in the
printed backup directory.

## Repository validation

Run all application-stack checks before provisioning or committing changes:

```bash
./scripts/validate.sh
```

The command checks Bash syntax, runs ShellCheck, validates the cloud-init YAML,
renders every Compose file, tests both Nginx configurations in the pinned Nginx
image, runs the domain-switch tests with fake commands, and checks the Git diff
for whitespace errors. It does not start the WordPress stacks.


For CI workflows and their setup, see the [automation guide](../.github/README.md).

## Container logs

Every service uses Docker's `json-file` logging driver. Each container keeps up
to three 10 MB log files. This limits local disk use while preserving support
for `docker compose logs`.

For one site, with its database secret loaded:

```bash
./scripts/site-compose.sh example-com logs --tail=100
```
