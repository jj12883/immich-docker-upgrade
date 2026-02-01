#!/usr/bin/env bash
#
# immich-upgrade.sh — Safe Immich upgrade helper for Synology Docker/Container Manager
#
# Copyright (c) 2026 jj12883
#
# MIT License
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND.

set -Eeuo pipefail

###############################################################################
# Immich Upgrade Script (Synology-friendly, dry-run default)
###############################################################################

# ----------------------------- UI helpers ------------------------------------
IS_TTY=0
[[ -t 1 ]] && IS_TTY=1

if [[ "$IS_TTY" -eq 1 ]] && command -v tput >/dev/null 2>&1; then
  C_RESET="$(tput sgr0)"
  C_BOLD="$(tput bold)"
  C_DIM="$(tput dim)"
  C_RED="$(tput setaf 1)"
  C_GREEN="$(tput setaf 2)"
  C_YELLOW="$(tput setaf 3)"
  C_BLUE="$(tput setaf 4)"
else
  C_RESET=""; C_BOLD=""; C_DIM=""
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi

STEP_NO=0
LAST_ACTION="initialising"

timestamp() { date "+%Y-%m-%d %H:%M:%S"; }

LOG_FILE=""
_write() {
  local line="$1"
  if [[ -n "$LOG_FILE" ]]; then
    printf "%s\n" "$line" | tee -a "$LOG_FILE" >&2
  else
    printf "%s\n" "$line" >&2
  fi
}

hr() { _write "$(timestamp) [----] ------------------------------------------------------------"; }

step() {
  STEP_NO=$((STEP_NO + 1))
  LAST_ACTION="$*"
  _write "$(timestamp) [STEP] ${C_BOLD}${STEP_NO}. $*${C_RESET}"
}

info() { _write "$(timestamp) [INFO] ${C_BLUE}ℹ${C_RESET} $*"; }
ok()   { _write "$(timestamp) [OK]   ${C_GREEN}✔${C_RESET} $*"; }
warn() { _write "$(timestamp) [WARN] ${C_YELLOW}▲${C_RESET} $*"; }
err()  { _write "$(timestamp) [ERR]  ${C_RED}✖${C_RESET} $*"; }

die() { err "$*"; exit 1; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

# ----------------------------- traps -----------------------------------------
recovery_hints() {
  err "Recovery hints:"
  err "  - Status: docker compose ps"
  err "  - Logs:   docker compose logs --tail=200"
  err "  - Retry:  ./immich-upgrade.sh --run --verbose"
  err "  - If stuck: docker compose down && docker compose up -d"
}

on_err() {
  local exit_code=$?
  local line_no="${1:-unknown}"
  local cmd="${2:-unknown}"
  hr
  err "Upgrade failed (exit ${exit_code}) at line ${line_no}"
  err "Last action: ${LAST_ACTION}"
  err "Command: ${cmd}"
  [[ -n "$LOG_FILE" ]] && err "Log file: ${LOG_FILE}"
  recovery_hints
  hr
  exit "$exit_code"
}
trap 'on_err "$LINENO" "$BASH_COMMAND"' ERR

on_int() {
  hr
  warn "Interrupted (Ctrl-C). No further actions will be taken."
  [[ -n "$LOG_FILE" ]] && warn "Log file: ${LOG_FILE}"
  recovery_hints
  hr
  exit 130
}
trap 'on_int' INT

# ----------------------------- spinner ---------------------------------------
NO_SPINNER=0
_spinner() {
  local pid="$1"
  local label="$2"
  local frames='|/-\\'
  local i=0

  if [[ "$IS_TTY" -ne 1 ]] || [[ "$NO_SPINNER" -eq 1 ]]; then
    wait "$pid"
    return $?
  fi

  while kill -0 "$pid" 2>/dev/null; do
    i=$(( (i + 1) % 4 ))
    printf "\r%s %s" "${C_DIM}${frames:$i:1}${C_RESET}" "$label" >&2
    sleep 0.12
  done
  printf "\r" >&2
  wait "$pid"
}

# ----------------------------- args ------------------------------------------
usage() {
  cat <<'EOF'
Immich Upgrade Script (Synology-friendly)

Default behaviour is DRY RUN (no changes).

Usage:
  ./immich-upgrade.sh                         # dry run (default)
  ./immich-upgrade.sh --dry-run               # dry run
  ./immich-upgrade.sh --run                   # execute (will modify containers)
  ./immich-upgrade.sh --run --yes             # non-interactive run
  ./immich-upgrade.sh --run --backup-db       # take Postgres backup first
  ./immich-upgrade.sh --run --no-backup-db    # skip Postgres backup
  ./immich-upgrade.sh --run --settle-seconds 30 # change settle wait (default 45)
  ./immich-upgrade.sh --run --no-settle        # skip settle wait entirely
  ./immich-upgrade.sh --verbose               # show commands being run
  ./immich-upgrade.sh --log-file PATH         # write logs to PATH
  ./immich-upgrade.sh --no-spinner            # disable spinner (CI/log capture)
  ./immich-upgrade.sh --help

Notes (Synology):
  - For --run, use root: sudo -i
  - This script does NOT remove volumes; it should not delete your media or DB data.
EOF
}

MODE="dry-run"
ASSUME_YES=0
VERBOSE=0
BACKUP_MODE="prompt"   # prompt | yes | no
SETTLE_TIMEOUT=45
SETTLE_ENABLED=1

while [[ $# -gt 0 ]]; do
  case "${1:-}" in
    --dry-run) MODE="dry-run"; shift ;;
    --run) MODE="run"; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --verbose) VERBOSE=1; shift ;;
    --no-spinner) NO_SPINNER=1; shift ;;
    --log-file)
      shift
      [[ $# -gt 0 ]] || die "--log-file requires a path"
      LOG_FILE="$1"
      shift
      ;;
    --backup-db) BACKUP_MODE="yes"; shift ;;
    --no-backup-db) BACKUP_MODE="no"; shift ;;
    --settle-seconds)
      shift
      [[ $# -gt 0 ]] || die "--settle-seconds requires a number"
      SETTLE_TIMEOUT="$1"
      shift
      ;;
    --no-settle) SETTLE_ENABLED=0; shift ;;
    --help|-h) usage; exit 0 ;;
    *) die "Unknown argument: ${1} (use --help)" ;;
  esac
done

IS_DRY_RUN=1
[[ "$MODE" == "run" ]] && IS_DRY_RUN=0

# ----------------------------- runner ----------------------------------------
run_cmd() {
  # Usage: run_cmd "desc" cmd arg...
  local desc="$1"; shift
  local -a cmd=( "$@" )

  LAST_ACTION="$desc"

  if [[ "$VERBOSE" -eq 1 ]]; then
    info "${C_DIM}↳ ${cmd[*]}${C_RESET}"
  fi

  if [[ "$IS_DRY_RUN" -eq 1 ]]; then
    printf "DRY-RUN: %q" "${cmd[0]}"
    local i
    for ((i=1; i<${#cmd[@]}; i++)); do
      printf " %q" "${cmd[$i]}"
    done
    printf "\n"
    [[ -n "$LOG_FILE" ]] && printf "DRY-RUN: %s\n" "${cmd[*]}" >> "$LOG_FILE"
    return 0
  fi

  "${cmd[@]}"
}

run_cmd_spinner() {
  # Usage: run_cmd_spinner "desc" cmd arg...
  local desc="$1"; shift
  local -a cmd=( "$@" )

  LAST_ACTION="$desc"

  if [[ "$VERBOSE" -eq 1 ]]; then
    info "${C_DIM}↳ ${cmd[*]}${C_RESET}"
  fi

  if [[ "$IS_DRY_RUN" -eq 1 ]]; then
    run_cmd "$desc" "${cmd[@]}"
    return 0
  fi

  ( "${cmd[@]}" ) &
  local pid=$!
  _spinner "$pid" "$desc"
}

# ----------------------------- env helpers -----------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

get_env() {
  # Reads KEY from .env without executing it.
  # Handles KEY=value or KEY="value" or KEY='value'
  local key="$1"
  local line
  line="$(grep -E "^[[:space:]]*${key}=" .env 2>/dev/null | tail -n 1 || true)"
  [[ -n "$line" ]] || return 1
  local val="${line#*=}"
  val="${val%$'\r'}"
  if [[ "$val" =~ ^\".*\"$ ]]; then val="${val:1:${#val}-2}"; fi
  if [[ "$val" =~ ^\'.*\'$ ]]; then val="${val:1:${#val}-2}"; fi
  printf "%s" "$val"
}

is_sensible_workdir() {
  # Extra safety for root-run scripts: refuse obviously wrong folders.
  # Rules:
  # - Must not be / or common Synology parent dirs (too shallow)
  # - Must not be a "logs"/"backups" directory (people often cd there)
  # - Must contain docker-compose.yml and .env
  # - Path depth must be >= 3 components (eg /volume1/docker/immich-app)
  local dir="$1"
  [[ -n "$dir" ]] || return 1

  case "$dir" in
    "/"|"/volume1"|"/volume1/"|"/volume1/docker"|"/volume1/docker/" )
      return 1
      ;;
  esac

  # Reject common non-project folders
  local base
  base="$(basename "$dir")"
  case "$base" in
    logs|log|backups|backup|tmp|temp)
      return 1
      ;;
  esac

  local depth
  depth="$(printf "%s" "$dir" | awk -F'/' '{print NF-1}')"
  [[ "$depth" -ge 3 ]] || return 1

  [[ -f "${dir}/docker-compose.yml" && -f "${dir}/.env" ]] || return 1
  return 0
}

get_compose_env_for_service() {
  # Usage: get_compose_env_for_service <service> <ENV_KEY>
  # Best-effort parse of `docker compose config` output.
  local svc="$1"
  local key="$2"
  "${COMPOSE[@]}" config 2>/dev/null | awk -v s="${svc}:" -v k="${key}:" '
    $0==s {in=1; next}
    in && $1=="environment:" {env=1; next}
    in && env && $1==k {print $2; exit}
    in && NF==0 {in=0; env=0}
  ' || true
}

# ----------------------------- compose detection -----------------------------
require_cmd docker

if docker compose version >/dev/null 2>&1; then
  COMPOSE=(docker compose)
else
  die "docker compose not available. (This script expects 'docker compose', not 'docker-compose'.)"
fi

# ----------------------------- preflight -------------------------------------
step "Preflight checks"
docker info >/dev/null 2>&1 || die "Docker daemon not accessible. Use: sudo -i"
[[ -f docker-compose.yml ]] || die "docker-compose.yml not found"
[[ -f .env ]] || die ".env not found"
ok "Found docker-compose.yml and .env"

if ! is_sensible_workdir "$SCRIPT_DIR"; then
  die "Refusing to run from an unexpected folder: $SCRIPT_DIR"
fi
ok "Folder sanity check: OK"

# Validate docker-compose.yml can be parsed/rendered.
SERVICES="$("${COMPOSE[@]}" config --services 2>/dev/null)" || die "docker-compose.yml appears invalid (docker compose config failed)"
[[ -n "$SERVICES" ]] || die "No services detected in docker-compose.yml"

# Start logging only after preflight passes (avoid creating logs in the wrong folder).
if [[ -z "$LOG_FILE" ]]; then
  local _logdir="$SCRIPT_DIR/logs"
  if [[ "$(basename "$SCRIPT_DIR")" == "logs" ]]; then _logdir="$SCRIPT_DIR"; fi
  mkdir -p "$_logdir"
  LOG_FILE="$_logdir/upgrade-$(date +%Y%m%d-%H%M%S).log"
fi
: > "$LOG_FILE" 2>/dev/null || die "Cannot write log file: $LOG_FILE"
ok "Logging to: $LOG_FILE"

SERVICES="${SERVICES:-$("${COMPOSE[@]}" config --services)}"
CONTAINER_NAMES="$("${COMPOSE[@]}" config | awk '$1=="container_name:"{print $2}')"

info "Mode: ${MODE} (dry-run is default)"
info "Working directory: ${SCRIPT_DIR}"
info "Services:"
# shellcheck disable=SC2086
printf "    - %s\n" $SERVICES | tee -a "$LOG_FILE" >&2

# ----------------------------- multi-stack guard -----------------------------
get_project_name() {
  # Compose project name precedence (without -p):
  # 1) COMPOSE_PROJECT_NAME env (if set by the user)
  # 2) top-level "name:" in docker-compose.yml (compose v2)
  # 3) folder basename (default)
  if [[ -n "${COMPOSE_PROJECT_NAME:-}" ]]; then
    printf "%s" "$COMPOSE_PROJECT_NAME"
    return 0
  fi

  local n
  n="$(awk -F': *' 'BEGIN{n=""} /^[[:space:]]*name:[[:space:]]*/ && $0 !~ /^[[:space:]]*#/ {print $2; exit}' docker-compose.yml 2>/dev/null || true)"
  if [[ -n "$n" ]]; then
    # strip quotes
    n="${n%$'\r'}"
    if [[ "$n" =~ ^\".*\"$ ]]; then n="${n:1:${#n}-2}"; fi
    if [[ "$n" =~ ^\'.*\'$ ]]; then n="${n:1:${#n}-2}"; fi
    printf "%s" "$n"
    return 0
  fi

  basename "$SCRIPT_DIR"
}

PROJECT_NAME="$(get_project_name)"
info "Compose project: ${PROJECT_NAME}"

# Guard: if any containers exist with this project name but from a different working_dir/config_files,
# refuse to proceed in --run mode (prevents cross-folder collisions when multiple stacks share the same project name).
guard_cross_project() {
  local offenders=0
  local names
  names="$(docker ps -a --filter "label=com.docker.compose.project=${PROJECT_NAME}" --format '{{.Names}}' 2>/dev/null || true)"
  [[ -n "$names" ]] || return 0

  while read -r cname; do
    [[ -n "$cname" ]] || continue
    local wd cfg
    wd="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$cname" 2>/dev/null || true)"
    cfg="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.config_files" }}' "$cname" 2>/dev/null || true)"

    # If labels are absent, we can't safely classify; treat as non-offender (compose sets these in normal cases).
    if [[ -z "$wd" && -z "$cfg" ]]; then
      continue
    fi

    if [[ "$wd" != "$SCRIPT_DIR" && ( -z "$cfg" || "$cfg" != *"$SCRIPT_DIR"* ) ]]; then
      offenders=$((offenders + 1))
      err "Project-name collision: container '${cname}' belongs to another folder."
      err "  working_dir: ${wd:-<none>}"
      err "  config_files: ${cfg:-<none>}"
    fi
  done <<<"$names"

  if [[ "$offenders" -gt 0 ]]; then
    hr
    err "Refusing to proceed: detected ${offenders} container(s) with compose project '${PROJECT_NAME}' that are not from:"
    err "  ${SCRIPT_DIR}"
    err "This usually means you have multiple Immich (or other) stacks sharing the same compose project name."
    err "Fix: give each stack a unique project name (preferred), then re-run:"
    err "  - change top-level 'name:' in docker-compose.yml, OR"
    err "  - set COMPOSE_PROJECT_NAME uniquely for each folder"
    hr

    if [[ "$IS_DRY_RUN" -eq 1 ]]; then
      warn "Dry-run: continuing so you can review the plan, but --run will abort until fixed."
      return 0
    fi
    return 1
  fi
  return 0
}

if guard_cross_project; then
  ok "Project-name collision guard: PASS"
else
  err "Project-name collision guard: FAIL"
  die "Compose project collision detected. See errors above."
fi

container_belongs_here() {
  local name="$1"
  docker inspect "$name" >/dev/null 2>&1 || return 1

  local wd cfg
  wd="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$name" 2>/dev/null || true)"
  cfg="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.config_files" }}' "$name" 2>/dev/null || true)"

  [[ -n "$wd" || -n "$cfg" ]] || return 2
  [[ "$wd" == "$SCRIPT_DIR" ]] && return 0
  [[ -n "$cfg" && "$cfg" == *"$SCRIPT_DIR"* ]] && return 0
  return 3
}

# ----------------------------- plan ------------------------------------------
step "Plan preview"
cat <<'EOF' | tee -a "$LOG_FILE" >&2
1) Optional Postgres pg_dump backup to ./backups (700 dir / 600 file)
2) docker compose pull
3) docker compose down (no volumes)
4) Remove leftover containers (compose-known IDs + safe, label-checked container_name)
5) docker compose up -d --remove-orphans
6) Health settle wait (default 45s) + PASS/WARN/FAIL summary
EOF

if [[ "$IS_DRY_RUN" -eq 1 ]]; then
  warn "Dry run only. No changes will be made."
else
  if [[ "$ASSUME_YES" -eq 1 ]] || [[ "$IS_TTY" -ne 1 ]]; then
    ok "Proceeding (non-interactive / --yes)"
  else
    read -r -p "Proceed with the upgrade? Type 'yes ${PROJECT_NAME}' to continue: " CONFIRM
    [[ "$CONFIRM" == "yes ${PROJECT_NAME}" ]] || { warn "Cancelled."; exit 0; }
  fi
fi

# ----------------------------- backup ----------------------------------------
detect_postgres_service() {
  # Best-effort detection of the Postgres service for common Immich compose layouts.
  #
  # Heuristics (in order):
  #  1) service name contains "postgres", "db", or equals "database" (Immich default)
  #  2) service defines POSTGRES_DB/POSTGRES_USER environment keys in compose config
  #  3) service image contains "postgres", "pgvector", "pgvecto", "pgvecto-rs"
  #
  # Returns the service name on success; empty/1 if uncertain.
  local svc

  # 1) name-based pass
  while read -r svc; do
    [[ -n "$svc" ]] || continue
    case "$svc" in
      *postgres*|*Postgres*|db|DB|database|Database)
        printf "%s" "$svc"
        return 0
        ;;
    esac
  done <<<"$SERVICES"

  # 2) environment-based pass
  while read -r svc; do
    [[ -n "$svc" ]] || continue
    local pgdb pguser
    pgdb="$(get_compose_env_for_service "$svc" "POSTGRES_DB")"
    pguser="$(get_compose_env_for_service "$svc" "POSTGRES_USER")"
    if [[ -n "$pgdb" || -n "$pguser" ]]; then
      printf "%s" "$svc"
      return 0
    fi
  done <<<"$SERVICES"

  # 3) image-based pass
  while read -r svc; do
    [[ -n "$svc" ]] || continue
    local img
    img="$("${COMPOSE[@]}" config | awk -v s="$svc" '
      $1==s":" {in=1; next}
      in && $1=="image:" {print $2; exit}
      in && NF==0 {in=0}
    ' 2>/dev/null || true)"

    if [[ -n "$img" ]]; then
      local low
      low="$(printf "%s" "$img" | tr '[:upper:]' '[:lower:]')"
      if [[ "$low" == *"postgres"* || "$low" == *"pgvector"* || "$low" == *"pgvecto"* || "$low" == *"pgvecto-rs"* ]]; then
        printf "%s" "$svc"
        return 0
      fi
    fi
  done <<<"$SERVICES"

  return 1
}

maybe_backup_db() {
  local svc
  svc="$(detect_postgres_service || true)"
  [[ -n "$svc" ]] || { warn "Postgres service not confidently detected; skipping backup."; info "Tip: Immich defaults to a DB service named 'database'"; return 0; }

  local db_user db_name
  # Prefer .env keys (standard Immich setup)
  db_user="$(get_env DB_USERNAME || true)"
  db_name="$(get_env DB_DATABASE_NAME || true)"

  # Fallback: read from rendered compose config (POSTGRES_USER/POSTGRES_DB) for the detected service
  if [[ -z "$db_user" ]]; then
    db_user="$(get_compose_env_for_service "$svc" "POSTGRES_USER" || true)"
  fi
  if [[ -z "$db_name" ]]; then
    db_name="$(get_compose_env_for_service "$svc" "POSTGRES_DB" || true)"
  fi

  if [[ -z "$db_user" || -z "$db_name" ]]; then
    warn "DB credentials not found (.env or compose config). Skipping backup."
    warn "Expected: DB_USERNAME + DB_DATABASE_NAME in .env OR POSTGRES_USER + POSTGRES_DB in compose."
    return 0
  fi

  local do_backup=0
  case "$BACKUP_MODE" in
    yes) do_backup=1 ;;
    no) do_backup=0 ;;
    prompt)
      if [[ "$IS_DRY_RUN" -eq 1 ]]; then
        do_backup=1
      elif [[ "$ASSUME_YES" -eq 1 ]] || [[ "$IS_TTY" -ne 1 ]]; then
        do_backup=1
      else
        read -r -p "Create a Postgres backup (pg_dump) before upgrading? [Y/n]: " ans
        if [[ -z "${ans:-}" || "$ans" =~ ^[Yy]$ ]]; then
          do_backup=1
        fi
      fi
      ;;
  esac

  [[ "$do_backup" -eq 1 ]] || { info "Skipping DB backup (per flags/prompt)."; return 0; }

  step "Postgres backup (pg_dump)"
  mkdir -p "$SCRIPT_DIR/backups"
  chmod 700 "$SCRIPT_DIR/backups" || true

  local ts backup_file
  ts="$(date +%Y%m%d-%H%M%S)"
  backup_file="$SCRIPT_DIR/backups/immich-db-${ts}.sql"

  local cid
  cid="$("${COMPOSE[@]}" ps -q "$svc" 2>/dev/null || true)"
  if [[ -z "$cid" ]]; then
    warn "Postgres container for service '${svc}' not running; skipping backup."
    return 0
  fi

  if [[ "$IS_DRY_RUN" -eq 1 ]]; then
    info "Would run: docker exec -t ${cid:0:12} pg_dump -U ${db_user} ${db_name} > ${backup_file}"
    return 0
  fi

  umask 077
  info "Backing up service '${svc}' to: ${backup_file}"
  docker exec -t "$cid" pg_dump -U "$db_user" "$db_name" > "$backup_file"
  chmod 600 "$backup_file" || true
  ok "Backup created: ${backup_file}"
}

maybe_backup_db

# ----------------------------- upgrade ---------------------------------------
START_TS="$(date +%s)"

step "Pulling images"
run_cmd_spinner "Pull images" "${COMPOSE[@]}" pull
ok "Images pulled (or planned)"

step "Stopping stack"
PRE_IDS="$("${COMPOSE[@]}" ps -aq || true)"
run_cmd "Compose down" "${COMPOSE[@]}" down
ok "Stack stopped (or planned)"

step "Cleaning leftover containers"
REMOVED=0
SKIPPED=0

# Deduplicate removals: the same container can appear as an ID from `ps -aq`
# and again via `container_name:` entries. We resolve everything to IDs first.
declare -A REMOVE_IDS=()

# 1) IDs observed before `down` (safe)
for cid in $PRE_IDS; do
  if docker inspect "$cid" >/dev/null 2>&1; then
    REMOVE_IDS["$cid"]=1
  fi
done

# 2) Named containers from compose config (only if label-matched to this folder)
for name in $CONTAINER_NAMES; do
  # If the container does not exist (common after `docker compose down`), don't treat it as a "skip".
  if ! docker inspect "$name" >/dev/null 2>&1; then
    info "Container ${name} not present; nothing to clean"
    continue
  fi

  if container_belongs_here "$name"; then
    cid="$(docker inspect -f '{{.Id}}' "$name" 2>/dev/null || true)"
    if [[ -n "$cid" ]]; then
      REMOVE_IDS["$cid"]=1
    else
      run_cmd "Remove named container ${name}" docker rm -f "$name"
      REMOVED=$((REMOVED + 1))
    fi
  else
    warn "Skipping ${name} (belongs to a different stack)"
    SKIPPED=$((SKIPPED + 1))
  fi
done

# Execute removals (unique IDs)
for cid in $(printf "%s
" "${!REMOVE_IDS[@]}" | sort); do
  run_cmd "Remove leftover container id=${cid}" docker rm -f "$cid"
  REMOVED=$((REMOVED + 1))
done
ok "Cleanup complete (removed=${REMOVED}, skipped=${SKIPPED})"

step "Starting stack"
run_cmd_spinner "Compose up" "${COMPOSE[@]}" up -d --remove-orphans
ok "Stack started (or planned)"

# ----------------------------- health settle ---------------------------------
health_status() {
  local id="$1"
  local state
  state="$(docker inspect -f '{{.State.Status}}' "$id" 2>/dev/null || true)"
  [[ "$state" == "running" ]] || { printf "notrunning"; return 0; }

  local hs
  hs="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$id" 2>/dev/null || true)"
  if [[ -z "$hs" ]]; then
    printf "nohealth"
  else
    printf "%s" "$hs"
  fi
}

settle_wait() {
  local timeout="${1:-45}"
  local interval=2
  local start end now last_report

  if [[ "$IS_DRY_RUN" -eq 1 ]]; then
    info "Would wait up to ${timeout}s for services to become healthy/running."
    return 0
  fi

  step "Health settle wait (up to ${timeout}s)"
  start="$(date +%s)"
  end=$((start + timeout))
  last_report="$start"

  while :; do
    local all_ok=1
    local any_unhealthy=0
    local any_notrunning=0
    local any_starting=0

    while read -r svc; do
      [[ -n "$svc" ]] || continue
      local cid st
      cid="$("${COMPOSE[@]}" ps -q "$svc" 2>/dev/null || true)"
      if [[ -z "$cid" ]]; then
        any_notrunning=1
        all_ok=0
        continue
      fi
      st="$(health_status "$cid")"
      case "$st" in
        healthy|nohealth) : ;;
        starting) any_starting=1; all_ok=0 ;;
        unhealthy) any_unhealthy=1; all_ok=0 ;;
        notrunning) any_notrunning=1; all_ok=0 ;;
      esac
    done <<<"$SERVICES"

    if [[ "$all_ok" -eq 1 ]]; then
      printf "\r%s\r" "" >&2
      ok "Services have settled (healthy/running)."
      return 0
    fi

    now="$(date +%s)"
    if (( now >= end )); then
      printf "\r%s\r" "" >&2
      if [[ "$any_unhealthy" -eq 1 || "$any_notrunning" -eq 1 ]]; then
        warn "Timed out waiting for full settle."
        return 1
      fi
      # Only healthchecks still "starting" — proceed with a softer warning.
      warn "Settle ended: healthchecks still starting (proceeding)."
      return 0
    fi

    # progress output (always)
    local remaining=$((end - now))
    printf "\r%sWaiting… %2ss remaining%s   " "${C_DIM}" "$remaining" "${C_RESET}" >&2

    # heartbeat every ~10s with a short status hint
    if (( now - last_report >= 10 )); then
      printf "\n" >&2
      if [[ "$any_unhealthy" -eq 1 ]]; then
        warn "Settle: one or more services unhealthy"
      elif [[ "$any_notrunning" -eq 1 ]]; then
        warn "Settle: one or more services not running yet"
      elif [[ "$any_starting" -eq 1 ]]; then
        info "Settle: waiting for healthchecks to complete"
      fi
      last_report="$now"
    fi

    sleep "$interval"
  done
}

if [[ "$SETTLE_ENABLED" -eq 1 ]]; then
  settle_wait "$SETTLE_TIMEOUT" || true
else
  info "Settle wait disabled (--no-settle)"
fi
printf "\n" >&2

# ----------------------------- sanity summary --------------------------------
step "Sanity checks + summary"
PASS=0
WARNN=0
FAIL=0

if [[ "$IS_DRY_RUN" -eq 1 ]]; then
  run_cmd "Compose ps" "${COMPOSE[@]}" ps || true
  warn "Dry-run: sanity checks not executed."
else
  "${COMPOSE[@]}" ps || true
  hr
  while read -r svc; do
    [[ -n "$svc" ]] || continue
    cid="$("${COMPOSE[@]}" ps -q "$svc" 2>/dev/null || true)"
    if [[ -z "$cid" ]]; then
      err "FAIL  ${svc}: no container id"
      FAIL=$((FAIL + 1))
      continue
    fi
    st="$(health_status "$cid")"
    case "$st" in
      healthy)
        ok "PASS  ${svc}: healthy"
        PASS=$((PASS + 1))
        ;;
      nohealth)
        warn "WARN  ${svc}: running (no healthcheck)"
        WARNN=$((WARNN + 1))
        ;;
      starting)
        warn "WARN  ${svc}: health=starting"
        WARNN=$((WARNN + 1))
        ;;
      unhealthy)
        err "FAIL  ${svc}: unhealthy"
        FAIL=$((FAIL + 1))
        ;;
      notrunning)
        err "FAIL  ${svc}: not running"
        FAIL=$((FAIL + 1))
        ;;
      *)
        warn "WARN  ${svc}: status=${st}"
        WARNN=$((WARNN + 1))
        ;;
    esac
  done <<<"$SERVICES"

  hr
  info "Sanity summary: PASS=${PASS}  WARN=${WARNN}  FAIL=${FAIL}"
  if [[ "$FAIL" -gt 0 ]]; then
    err "One or more services failed. Check logs: ${COMPOSE[*]} logs --tail=200"
  fi
fi

END_TS="$(date +%s)"
ELAPSED=$((END_TS - START_TS))

step "Done"
hr
ok "Completed"
info "Elapsed: ${ELAPSED}s"
info "Mode: ${MODE}"
info "Log file: ${LOG_FILE}"
info "Quick logs: ${COMPOSE[*]} logs --tail=200"
hr
