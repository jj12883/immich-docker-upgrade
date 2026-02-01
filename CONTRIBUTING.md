# Contributing

Thanks for taking a look.

## Maintenance expectations

This repo is **community-maintained**. The original author may not respond quickly (or at all) to issues/PRs.

If you need urgent help, please also ask in the Immich community channels and link back to your issue here.

## Principles (please keep)

- Keep it **dry-run by default** (require `--run`).
- Avoid behaviour that could remove user data (eg `docker compose down -v`).
- Preserve label-based safety checks for multi-stack hosts.
- Prefer failing safe (abort / skip) over “best guesses”.

## Pull requests

Small PRs are easiest to review/merge by future maintainers.

Please include:
- What changed and why
- Any new flags / behaviour changes documented in `README.md`
- Testing notes (host OS + Docker/Compose versions + scenario)

## Issues

When reporting a bug, please include:
- Host OS (eg Synology DSM / Ubuntu / Debian) and whether you used root/sudo
- `docker --version` and `docker compose version`
- The exact command you ran
- A redacted log file from `./logs/` (remove hostnames, paths, usernames if needed)
