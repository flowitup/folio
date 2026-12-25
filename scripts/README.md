# Scripts

Three groups: a local E2E smoke test, the host-side deploy/rollback scripts
(installed in `/opt/folio/scripts/` by the owner, never by CI: see
[Installing the host files](#installing-the-host-files)), and the host cron
backup jobs.

## smoke-test.sh

**Broken today — kept for reference.** It predates the Folio rename and
phone-only sign-in:

1. `BACKEND_DIR`/`FRONTEND_DIR` are hard-coded to `construction-back-end` /
   `construction-front-end` (not env-overridable). The script stops at
   "Directory not found" unless you edit them or symlink the submodules to
   those names.
2. The seed step runs `scripts/seed.py --with-admin`, which now needs
   `ADMIN_EMAIL` and a French `ADMIN_PHONE`. This script never passes the
   phone, so seeding fails, is reported as a warning, and the run carries on
   as if it had seeded.
3. The login test POSTs email+password to `/api/v1/auth/login`, which no
   longer exists (sign-in is `otp/request` + `otp/verify` in
   `folio-back-end/app/api/v1/auth/routes.py`).

What it does: starts folio-back-end's own `docker-compose.yml` (api,
db, redis — not this repo's compose files), runs `flask db upgrade` and the
seed, starts the frontend with `npm run dev` (installing `node_modules` and
copying `.env.example` to `.env.local` if they're missing; on a remote
`--context` it uses folio-front-end's compose instead), then calls a few API
routes and checks the frontend responds. Runs on a developer machine; not
invoked by CI — the deploy workflows smoke-test prod with their own inline
curl checks.

```bash
./smoke-test.sh [OPTIONS]
```

| Option | Description |
|--------|-------------|
| `--cleanup` | Stop all services after verification |
| `--cleanall` | Stop backend containers, drop backend volumes/images, then `docker builder/image/volume prune -f` **host-wide** (not scoped to this project) |
| `--quick SVC` | Skip the full setup; rebuild + restart only `api`, `frontend`, or `all` |
| `--context NAME` | Docker context to use (default: `default`) |
| `--host IP` | Remote host IP (required with `--context`) |
| `--timeout N` | Health-check timeout in seconds (default: `120`) |
| `--help, -h` | Show help |

Side effects: `--context` runs `docker context use` and never switches back;
`--quick frontend|all` runs `pkill -f "next dev"`, which stops every Next.js
dev server on the machine, including other checkouts'.

Env vars: `ADMIN_EMAIL` (default `admin@example.com`), `ADMIN_PASSWORD`
(default `password123`) — sent to the seed step and to the removed
email/password login. The seed script ignores the password and needs
`ADMIN_PHONE`, which this script does not pass.

Exit codes: `0` all steps passed, `1` a step failed (or an unknown/invalid
option), `0` for `--help`.

## deploy/ci-deploy.sh

The forced command of the CI deploy key (`folio-ci-deploy`, the
`HETZNER_SSH_KEY` secret). Root's `authorized_keys` holds that key as

```
restrict,command="/opt/folio/scripts/ci-deploy.sh" ssh-ed25519 <key> folio-ci-deploy
```

so whatever a client asks for, sshd runs this script instead. The one request
it accepts, as the whole command string, is

```
deploy <api|frontend> <sha: 7-40 lowercase hex> <host-files sha256: 64 lowercase hex>
```

with a short-lived Artifact Registry access token as the first line of stdin.
It logs Docker in to Artifact Registry with a throwaway config, runs
`deploy-runner.sh <sha> <service>` with a clean environment (nothing from the
SSH session) and no stdin, deletes the config, and exits with
`deploy-runner.sh`'s status. Anything else (a shell, any other command, sftp
or scp, a request in any other shape) is refused before anything runs, and
`restrict` rules out a PTY and port, agent and X11 forwarding. Both deploy
workflows send a shell request first and stop unless it is refused.

The last field is the sha256 of the host files concatenated in this order:
`ci-deploy.sh`, `deploy-runner.sh`, `wait-healthy.sh`, `rollback.sh`,
`docker-compose.yml`, `docker-compose.prod.yml`. The workflow computes it
over its checkout, and the host refuses to deploy while its own copies hash
differently. A change to any of them therefore waits for the owner to install
it (next section) instead of deploying a new image against old compose files.

Every decision is logged to the journal: `journalctl -t folio-ci-deploy`.

Exit codes: `2` refused, with one of `rejected: unexpected command`,
`rejected: host files differ from the workflow's checkout (host …, workflow …)`,
`rejected: host files are missing` or `rejected: no registry token on stdin`
on stderr; `1` registry login failed; otherwise `deploy-runner.sh`'s status,
or 128+n when a signal ends it (a dropped SSH connection kills a running
deploy, as it always has).

Tests: `uvx pytest scripts/deploy/tests` (hermetic: stub `docker`, `logger`,
`ssh` and `gcloud` on `PATH`, a temporary host layout, no daemon or network).
They also run the two workflows' guard and deploy steps against the stubs. They
check that the dispatch payload and the manual inputs reach the workflows'
scripts only through `env:`, and that hostile values are rejected without being
run. They run on every pull request that touches these scripts or workflows
(`.github/workflows/test-deploy-scripts.yml`).

## Installing the host files

CI can't write to the host, so the owner installs the host files with the
owner's own admin SSH key (the `folio-prod` alias below), once the change
that touches them has merged to `master` and while no deploy is running
(`gh run list -R flowitup/folio`). Run it from the root of a clone of this
repository. The files all come from one `master` commit, and each one is
replaced by an atomic rename, so a script that is already running keeps
reading its old copy. The two digests printed at the end, the host's and the
local one, must be the same:

```bash
git fetch origin && ref=$(git rev-parse origin/master)
files=(scripts/deploy/ci-deploy.sh scripts/deploy/deploy-runner.sh scripts/deploy/wait-healthy.sh
       scripts/deploy/rollback.sh docker-compose.yml docker-compose.prod.yml)
git archive "$ref" "${files[@]}" | ssh folio-prod 'set -e
  s=$(mktemp -d); trap "rm -rf $s" EXIT; tar -x -C "$s"
  for f in ci-deploy deploy-runner wait-healthy rollback; do
    install -o root -g root -m 755 "$s/scripts/deploy/$f.sh" "/opt/folio/scripts/.$f.sh.new"
    mv -f "/opt/folio/scripts/.$f.sh.new" "/opt/folio/scripts/$f.sh"
  done
  for f in docker-compose.yml docker-compose.prod.yml; do
    install -o root -g root -m 644 "$s/$f" "/opt/folio/.$f.new"
    mv -f "/opt/folio/.$f.new" "/opt/folio/$f"
  done
  cd /opt/folio && cat scripts/ci-deploy.sh scripts/deploy-runner.sh scripts/wait-healthy.sh \
    scripts/rollback.sh docker-compose.yml docker-compose.prod.yml | sha256sum'
for f in "${files[@]}"; do git show "$ref:$f"; done | sha256sum
```

A deploy refused with `host files differ` names both digests. Install the
files, then re-run the failed job if it started after the change merged; a
run that started earlier hashed the old files, so dispatch a new one from
`master` instead.

## deploy/deploy-runner.sh

Host-side deploy: pulls the new image from Artifact Registry, runs backend DB
migrations, swaps the container(s) with `--no-deps`, then waits for health.
Run by `ci-deploy.sh` (above) for the parent's `deploy-backend.yml` /
`deploy-frontend.yml` workflows, with a throwaway Docker config that holds
the Artifact Registry login for that deploy only.

```bash
/opt/folio/scripts/deploy-runner.sh <git-sha> <service>
```

`<service>` is `api` or `frontend`. Migrations run with `lock_timeout=120s`, so a lock held by another
session fails the migration after two minutes instead of hanging the deploy.

Exit codes: `2` invalid service or malformed SHA; any other failed step
aborts the script non-zero (`set -euo pipefail`); `0` on success.

## deploy/wait-healthy.sh

Polls a compose service's container until Docker reports it `healthy`, or
just `running` for services with no healthcheck (e.g. `redis`). Called by
`deploy-runner.sh` and `rollback.sh`; not invoked directly by CI.

```bash
/opt/folio/scripts/wait-healthy.sh <service>
```

Env vars: `COMPOSE_PROJECT_NAME` (default `folio`) builds the container name
`<project>-<service>-1`; `RETRIES` (default `30`) and `SLEEP_SEC` (default
`5`) control the poll loop (~150s timeout by default).

Exit codes: `0` healthy, `1` timeout (dumps the container's last 50 log
lines to stderr) or missing argument.

## deploy/rollback.sh

Manual rollback to a prior image tag, run over SSH by an operator (see root
`README.md` "Rollback" for the full procedure, including the registry login
the host needs first). It doesn't run or reverse migrations: the old code runs
against the newer schema, so only roll back across releases without breaking
schema changes; prefer rolling forward with a fix.

```bash
/opt/folio/scripts/rollback.sh <service> [<sha>]
```

`<service>` is one of `api`, `frontend`. Always pass
`<sha>`. Without it, the script lists the image's Artifact Registry tags
(newest first, skipping `latest`/`stable`/`prod`) and takes the newest one
that isn't the running container's OCI revision label. That is the previous
release only when the running image is the newest build: after a deploy that
failed before its swap, or after an earlier rollback, it returns the newer,
broken build. The lookup needs `gcloud` with Artifact Registry read access on
the host.

Env vars: `PROJECT_ID` (default `flowitup-folio-prod`), `REGION` (default
`europe-west1`), `AR_REPO` (default `folio`) — used to build the Artifact
Registry image path.

Exit codes: `2` invalid service or malformed SHA; `1` missing argument, no
previous tag found, or any failed step (`gcloud`, pull, `up`, health-wait);
`0` on success.

## backup/

Jobs that cron runs on the prod host. A deploy never syncs this folder: the host only changes when
someone runs the installer there.

| Script | When (UTC) | What it does |
|---|---|---|
| `pg-dump.sh` | 03:00 | Dumps the database to `pg-dumps/<date>.dump` in the backup bucket |
| `minio-mirror.sh` | 03:30 | Copies the uploaded files to `minio-mirror/` in the same bucket |
| `verify-latest-dump.sh` | 04:30 | Restores last night's dump into a throwaway Postgres and checks that the file copy finished |
| `purge-deleted-files.sh` | 02:30, optional | Erases for good what users deleted more than 30 days ago |
| `send-reminders.sh` | every 15 min, optional | Pushes the scheduled reminders to users' phones |

### Install or update

```bash
scp -r scripts/backup root@<prod-host>:/root/folio-backup-scripts
ssh root@<prod-host> /root/folio-backup-scripts/install-backup-cron.sh   # the three backup jobs
```

Add `--with-reminders` and `--with-purge` for the two optional jobs. The cron file
(`/etc/cron.d/folio-backups`) holds exactly what the last run asked for, so leaving an option out stops
that job. The previous cron file is kept in `/root`.

### Know when a backup fails

A failed job is only a line in the log unless `BACKUP_PING_URL` is set in `/opt/folio/.env`. Put the
address of a "dead man's switch" there, for example a free check at healthchecks.io with a period of one
day and a grace of three hours. `verify-latest-dump.sh` calls it only when the dump restores and the
files are copied, and the service e-mails you when the call does not come. A server that is down is
noticed the same way.

By hand:

```bash
journalctl -t pg-dump -t minio-mirror -t backup-verify --since -3days | grep -E 'ok:|ERROR|ABORT'
```

### Good to know

- The host has no `gcloud`. The uploads use `mc`, an S3 client, in a throwaway container, with the key
  pair `GCS_HMAC_ACCESS_KEY` / `GCS_HMAC_SECRET_KEY` from `/opt/folio/.env`.
- MinIO deleted its own images from Docker Hub and Quay in September 2026. The scripts use a maintained
  build of the same client, `cgr.dev/chainguard/minio-client`; `MC_IMAGE` overrides it. The weekly
  clean-up of unused images on the host removes it, and the next run downloads it again.
- One dump per day: the key can add objects but not replace or delete them, so a second `pg-dump.sh` on
  the same day fails. That is expected.
- `minio-mirror.sh` stops with `ABORT` when the number of files drops by more than 5% since the last
  good run, so that an emptied MinIO never reaches the backup. After a real clean-up, delete
  `/var/lib/folio/last-mc-count` and run it again.
- To restore for real, download a dump from the bucket and run
  `pg_restore --clean --if-exists --no-owner -d <database>`; `verify-latest-dump.sh` shows the steps.

### purge-deleted-files.sh

Deleting a document, photo, video or analysis in the app only hides it. This job erases the rows and
their files once they have been deleted for `RETENTION_DAYS` (default 30), plus uploads that were
never confirmed, once a day old. It runs `scripts/purge_soft_deleted_files.py` in the `api` container,
before the 03:30 copy.

### send-reminders.sh

Runs `scripts/send_scheduled_reminders.py` in the `api` container, which reads the Paris clock:

- managers: "no attendance logged today", 19:30 to 22:00 on working days, for sites that logged
  attendance in the last 7 days and have nothing for today;
- company admins: overdue invoices, Mondays 09:00 to 18:00;
- company admins: the summary of the month just ended, on the 1st, 09:00 to 18:00.

Every send is recorded, so a person gets a reminder once and at most one push a day. To see what would
be sent without sending anything:

```bash
cd /opt/folio && docker compose -f docker-compose.yml -f docker-compose.prod.yml --env-file .env \
  exec -T -e PYTHONPATH=/app api python scripts/send_scheduled_reminders.py --dry-run
```
