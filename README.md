> **Status:** v0.0.8 (community‑maintained)
>
> This script is provided as‑is. I may not actively maintain it, but issues and pull requests are welcome.

# Immich Docker Upgrade Helper

A **Synology-friendly**, **dry-run-by-default** helper to upgrade an **Immich** stack using **Docker Compose v2** (**`docker compose`**, not `docker-compose`).

Tested primarily on **Synology DSM**, but it should work on most **Linux** hosts that run Docker Engine + Docker Compose v2.


It’s designed to be boring in the best way: predictable, defensive, and safe on multi-stack hosts.

## Compatibility

- **Supported (expected):** Linux hosts running Docker Engine + Docker Compose v2 (`docker compose`).
- **Tested most on:** Synology DSM shell (admin + root).
- **Not supported:** legacy `docker-compose` (Compose v1).
- **Not tested:** Portainer-managed stacks, Kubernetes/Helm, rootless Docker, Windows/macOS Docker Desktop.

If `docker compose config` works in your Immich folder, this script should behave the same.

---

## What it does

When you run with `--run`, it:

1. (Optional) creates a **Postgres backup** via `pg_dump` into `./backups/`
   - detects common Immich DB services such as `database` / `db` / `postgres*` and Postgres images (including pgvector/vectorchord/pgvecto-rs variants)  
   - directory permission: `700`  
   - file permission: `600`
2. `docker compose pull`
3. `docker compose down` *(no volumes)*
4. removes leftover containers that can cause **container_name conflicts** (deduplicated):
   - collects compose-known container IDs seen before `down` *(safe)*
   - collects `container_name:` containers **only if** Docker Compose labels match this folder
   - removes each container once (even if it appears by both ID and name):
     - `com.docker.compose.project.working_dir` and/or  
     - `com.docker.compose.project.config_files`
5. `docker compose up -d --remove-orphans`
6. waits briefly (default **45 seconds**) for services to “settle”, then prints a **PASS/WARN/FAIL** summary

By default it also writes a log file: `./logs/upgrade-YYYYmmdd-HHMMSS.log`

---

## What it does *not* do

- It does **not** remove volumes (`down` is run without `-v`)
- It does **not** delete your media or DB data
- It does **not** try to be clever with migrations or config changes
- It does **not** support `docker-compose` (this repo targets `docker compose`)

---

## Quickstart

Dry run (default):

```bash
./immich-upgrade.sh
```

Run the upgrade (Synology):

```bash
sudo -i
cd /volume1/docker/immich-app
./immich-upgrade.sh --run
```

Non-interactive (good for automation):

```bash
./immich-upgrade.sh --run --yes --no-spinner
```

Force DB backup on every run:

```bash
./immich-upgrade.sh --run --backup-db
```

Skip DB backup entirely:

```bash
./immich-upgrade.sh --run --no-backup-db
```

Show commands as they run:

```bash
./immich-upgrade.sh --run --verbose
```

Custom log location:

```bash
./immich-upgrade.sh --run --log-file /volume1/docker/immich-app/logs/upgrade.log
```

### Which file should I run?

The repo ships a single script, **`immich-upgrade.sh`**.

If you’ve downloaded a versioned file (eg `immich-upgrade.v008.sh`), it should be identical to the release it came from — but for day-to-day use, rename it to `immich-upgrade.sh` and run it from your Immich folder.


Settle wait (default is **45 seconds**):

```bash
./immich-upgrade.sh --run --settle-seconds 30
```

Skip settle wait entirely:

If only healthchecks are still `starting` at the end of the settle window (common for Postgres on slower disks), the script will proceed with a warning instead of treating it as a hard failure.

```bash
./immich-upgrade.sh --run --no-settle
```


---
---

## Multiple Immich instances on the same NAS

This script is **multi-stack safe** as long as each stack uses a **unique Compose project name** (the default is usually the folder name).

If you run multiple stacks with the *same* project name (for example, both `docker-compose.yml` files include `name: immich`, or you set `COMPOSE_PROJECT_NAME=immich` in more than one folder), then **Compose will treat them as one project** and commands like `docker compose down` may affect both.

To prevent surprises, the script includes a **preflight guard**:

- It detects any containers with the same `com.docker.compose.project` label as this stack
- If those containers’ `com.docker.compose.project.working_dir` / `…config_files` do **not** match the current folder, the script **refuses to run** in `--run` mode

### Fix

Give each stack a unique project name:

- Preferred: change the top-level `name:` in `docker-compose.yml` (eg `immich-app`, `immich-test`), or
- Set `COMPOSE_PROJECT_NAME` uniquely per folder when running Compose


## Environment variables

The script never `source`s your `.env`. It only reads a small subset to support optional Postgres backups:

- `DB_USERNAME`
- `DB_DATABASE_NAME`

If those are not present, it will try a best-effort fallback by reading the rendered Compose config for:

- `POSTGRES_USER`
- `POSTGRES_DB`

If values are still ambiguous, it will **skip** the backup rather than guess.


## Folder assumptions

Run the script from (or inside) your Immich folder, e.g.:

- `/volume1/docker/immich-app/`
  - `docker-compose.yml`
  - `.env`
  - `library/`
  - `postgres/`

---

## Troubleshooting

Status:

```bash
docker compose ps
```

Logs:

```bash
docker compose logs --tail=200
```

Re-run with details:

```bash
./immich-upgrade.sh --run --verbose
```

If you see **“Docker daemon not accessible”** on Synology, you’re likely not running as root. Use:

```bash
sudo -i
```

---

## Licence

MIT.

Copyright (c) 2026 **jj12883**.

I’m keeping this project anonymous-by-handle. The simplest way to contact me is via GitHub issues on the repo.

## Maintenance

I may not actively maintain this. If you want to adopt it, feel free to fork and take ownership. If you do maintain it, please:

* keep it **dry-run by default**
* avoid any behaviour that could remove user data (eg `down -v`)
* preserve the label-based cleanup rules (so multi-stack hosts stay safe)

## Safety notes

* **Dry-run is default.** You must pass `--run`.
* The script runs `docker compose down` **without** `-v`.
* It validates your compose file via `docker compose config` before doing anything.
* Cleanup targets are limited to containers Docker Compose can prove belong to this project folder.
* Confirmation is explicit: you must type `yes <project>` (eg `yes immich`) unless you use `--yes`.

## Notes

* It’s normal on some systems for Postgres to show `health: starting` for a minute or two even when everything is fine. The settle timer is just a courtesy pause — the sanity table is the real “what’s up right now” snapshot.
