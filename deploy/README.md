# Production

Production runs on a single Ubuntu 24.04 server from a checkout at
`/home/nathan/clubfinder`, as user `nathan`. All paths in `deploy/` are
hardcoded to that location. Every component reads its secrets from a
gitignored `.env` in its own directory (see the `.env.example` next to it).

## Services

| Service | Port | Runs as | Started by |
|---|---|---|---|
| nginx | 80, 443 | system package | `nginx.service`; site `deploy/nginx/sveltekit.config` → `/etc/nginx/sites-available/`, symlinked in `sites-enabled/`. TLS via certbot (`/etc/letsencrypt/live/clubfindr.com/`) |
| clubfindr (SvelteKit) | 3000 | `node build/index.js` under PM2 | `pm2-nathan.service` runs `pm2 resurrect` at boot; process defined in `clubfindr/ecosystem.config.cjs` |
| barfindr | – | venv `barfindr/.venv` | `barfindr.service` (`python -m src.barfindr.main`: initialises services, then idles; no HTTP port) |
| barfindr Celery worker | – | venv `barfindr/.venv` | `barfindr-celery-worker.service` → `barfindr/run_celery_worker.sh` (queues `celery,spotify,maintenance`) |
| barfindr Celery beat | – | venv `barfindr/.venv` | `barfindr-celery-beat.service` |
| PostgreSQL 16 | 5432 | system package `postgresql-16`, cluster `16-main` | `postgresql@16-main.service`; database `clubfindr`, schema `clubfindr` |
| Redis 7 | 6379 (localhost) | system package `redis-server` | `redis-server.service`; Celery broker for both Python services |
| Cron | – | user `nathan` crontab | lines in `deploy/cron/clubfinder.crontab` |

nginx sends everything (including `/api/spotify/`) to clubfindr on :3000.
spotify_service (the Flask API on :5000 and its two Celery units) is retired,
along with the unused nginx `location /api/user/` block that pointed at it;
`deploy/TEARDOWN-spotify-service.md` is the server-side removal.

## Firewall

ufw denies incoming traffic by default. `deploy/ufw-rules.sh` recreates the
rules (order matters; ufw uses the first match):

| Port | Rule |
|---|---|
| 22 | open |
| 80, 443 | Cloudflare IP ranges only; the site is only reachable through Cloudflare |
| 3000 | open to anyone, so node can be reached directly, bypassing nginx and Cloudflare |
| 5000 | no rule (default deny); was spotify_service, retired, nothing listens |
| 5432 | 127.0.0.1 and the Docker networks 172.17.0.0/16 and 172.30.0.0/16; denied otherwise |

Postgres itself (`pg_hba.conf`) also accepts md5 logins for any user and database
from those two Docker networks.

Toolchain: Node 24 via nvm, reached through the symlink `~/.local/node24` (clubfindr
pins the major in `.nvmrc`/`engines`, and `ecosystem.config.cjs` pins the interpreter;
see `clubfindr/docs/PRODUCTION_HANDOVER.md` for the move from 18.19.1, which stays
installed for rollback). pnpm comes from Node 24's corepack (`~/.local/node24/bin/pnpm`,
version from `packageManager`). PM2 5.4.2 is installed globally with pnpm
(`~/.local/share/pnpm`). The server is ARM64, and the interactive shell defaults to
nvm's Node 26, so neither PM2 nor the right pnpm is on the default PATH:

```bash
export PATH=/home/nathan/.local/share/pnpm:/home/nathan/.local/node24/bin:$PATH
```

## Installing from the repo

```bash
# systemd units
sudo cp deploy/systemd/*.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now barfindr barfindr-celery-worker barfindr-celery-beat

# nginx
sudo cp deploy/nginx/sveltekit.config /etc/nginx/sites-available/
sudo ln -s /etc/nginx/sites-available/sveltekit.config /etc/nginx/sites-enabled/
sudo certbot --nginx -d clubfindr.com -d www.clubfindr.com
sudo nginx -t && sudo systemctl reload nginx

# clubfindr under PM2
cd clubfindr && pnpm install && pnpm build
pm2 start ecosystem.config.cjs && pm2 save
sudo systemctl enable pm2-nathan   # or: pm2 startup systemd

# cron: merge deploy/cron/clubfinder.crontab into `crontab -e`

# firewall
sudo bash deploy/ufw-rules.sh

# let the deploy workflow restart the three barfindr services (and nothing else)
sudo install -m 0440 -o root -g root deploy/sudoers/clubfinder-deploy /etc/sudoers.d/clubfinder-deploy
sudo visudo -cf /etc/sudoers.d/clubfinder-deploy
```

Both Python components run from a plain venv on the system Python (3.12), not Anaconda
(retired 2026-12-18). The venvs are gitignored; build them before the units or the cron job
first run:

```bash
cd /home/nathan/clubfinder/barfindr
/usr/bin/python3 -m venv .venv && .venv/bin/pip install -r requirements.txt -c constraints.txt
cd ../data_collection
/usr/bin/python3 -m venv .venv && .venv/bin/pip install -r constraints.txt
```

barfindr's `constraints.txt` holds Celery's own dependencies at working versions: unpinned,
pip picks a kombu that rejects the pinned redis 5.0.1 and the worker crash-loops.
data_collection installs from `constraints.txt`, the exact versions production runs;
`requirements.txt` there is mostly unpinned and resolves to pandas 3 / numpy 2, which the
scrapers have not been run against.

## Restarting

```bash
# clubfindr: env vars are baked in at build time, so rebuild after changing .env
cd clubfindr && pnpm build && pm2 restart clubfindr

# Python services
sudo systemctl restart barfindr barfindr-celery-worker barfindr-celery-beat

# nginx
sudo nginx -t && sudo systemctl reload nginx
```

Status: `pm2 ls`, `systemctl status <unit>`.

## Deploys

**Pushing to `main` deploys to production** once Main CI passes for that commit
(`.github/workflows/deploy.yml`). The workflow SSHes in as `nathan` and runs
`deploy/deploy.sh <sha>` from the commit being deployed. That script:

1. Refuses to run if the checkout is not on `main`, has uncommitted changes to
   tracked files, or the commit is not a fast-forward.
2. **Fails before changing anything if a `requirements*.txt` or `constraints.txt` changed** in
   barfindr or data_collection. Python packages are installed
   by hand; the error message lists the commands.
   **New or changed `clubfindr/migrations/*.sql` are applied automatically**
   (connection from `clubfindr/.env`, file-name order, each in its own
   transaction) once every other preflight check has passed and before the
   checkout moves, so new code never runs against a database that lacks its
   tables. The old code keeps serving meanwhile, so the deploy instead stops
   and prints the manual commands if a migration drops, truncates, deletes or
   renames anything, fails, or the database can't be reached; apply it by
   hand, then finish with `MIGRATIONS_APPLIED=1` (which skips the automatic
   step). CI applies every migration too (`clubfindr/dev/check-migrations.sh`).
3. Checks it can restart the units it will need (passwordless sudo from
   `deploy/sudoers/clubfinder-deploy`), then fast-forwards the checkout.
4. Redeploys only components whose code changed (changes to `*.md`,
   `.env.example` and `docs/` are ignored):
   - clubfindr: `pnpm install --frozen-lockfile`, `pnpm build`,
     `pm2 startOrReload ecosystem.config.cjs --update-env`, `pm2 save`, then
     `GET 127.0.0.1:3000/` must return 200.
   - barfindr: restart the three units, then each must be active and not
     restarted again 10 s later.
   - data_collection: nothing to restart (cron).
5. Never applies `deploy/` files (units, nginx, cron, ufw, sudoers); it lists
   changed ones so you can install them by hand.

Deploys run one at a time. If one fails, the job fails with a `DEPLOY FAILED:`
line; the log prints the previous commit for rollback
(`git reset --hard <prev>` on the server, then rebuild/restart as above).
Test locally with `DRY_RUN=1 deploy/deploy.sh <sha>`.

## Logs

| Component | Location |
|---|---|
| clubfindr | `~/.pm2/logs/clubfindr-out-0.log`, `~/.pm2/logs/clubfindr-error-0.log` (`pm2 logs clubfindr`) |
| systemd services | journald: `sudo journalctl -u <unit> -f` (`nathan` is not in `adm`/`systemd-journal`, so sudo is needed) |
| data_collection | `data_collection/logs/`; cron output in `~/cron.log`. `cleanup_logs.sh` clears logs older than 14 days or over 10 MB weekly |
| nginx | `/var/log/nginx/` |
| PostgreSQL | `/var/log/postgresql/postgresql-16-main.log` |

## Scheduled jobs

- `data_collection/run_data_collection.sh`: daily 02:00, done before 08:00
  (up to ~30 min per city: timeouts of 5, 10 and 15 min for the event fetch,
  Spotify and SoundCloud). Scrapes the next 15 days of events per city, so if
  it stops, the app and /clubs run out of events about two weeks later. Its
  database login is `PG_*` in `clubfindr/.env` (`config()` in
  `data_collection/utils.py`; `database.ini` is no longer read). Runs from
  `$HOME`, so `~/event_fetcher.log` and the SoundCloud progress file
  `~/api_call_log.json` live there. It was disabled from 2026-10-03 to
  2026-11-18: RA dropped the `venueSearch` GraphQL query (Aug 2025), which only
  lost venue coordinates and filled `~/event_fetcher.log`; the fetcher now
  takes them from the event listing.
- `data_collection/cleanup_logs.sh`: Sundays 00:00.
