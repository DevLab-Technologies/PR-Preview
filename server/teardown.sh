#!/usr/bin/env bash
# teardown.sh — Stop and remove a Docker Compose preview environment.
#
# Usage:
#   teardown.sh PR_NUMBER COMPOSE_PROJECT DEPLOY_DIR DOMAIN CONFIG_DIR
#
# Idempotent: safe to run even if the environment was partially deployed
# or already removed.

set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
PR_NUMBER="${1:?PR_NUMBER is required}"
COMPOSE_PROJECT="${2:?COMPOSE_PROJECT is required}"
DEPLOY_DIR="${3:?DEPLOY_DIR is required}"
DOMAIN="${4:?DOMAIN is required}"
CONFIG_DIR="${5:?CONFIG_DIR is required}"

CADDY_SITES_DIR="${PR_PILOT_CADDY_SITES_DIR:-/opt/pr-pilot/caddy-sites}"
CADDYFILE="${PR_PILOT_CADDYFILE:-/opt/pr-pilot/Caddyfile}"
LOG_PREFIX="[teardown][${COMPOSE_PROJECT}]"

# Derive the safe repo name from the compose project name.
# COMPOSE_PROJECT pattern: {safe-repo-name}-pr-{number}
# Extract everything before the last "-pr-{number}" segment.
SAFE_REPO_NAME="${COMPOSE_PROJECT%-pr-*}"
SITE_CONF="${CADDY_SITES_DIR}/pr-${PR_NUMBER}-${SAFE_REPO_NAME}.caddy"

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------
log()  { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) ${LOG_PREFIX} INFO  $*"; }
warn() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) ${LOG_PREFIX} WARN  $*" >&2; }
err()  { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) ${LOG_PREFIX} ERROR $*" >&2; }

# ---------------------------------------------------------------------------
# Utility: read a key from pr-pilot.yml
# ---------------------------------------------------------------------------
_yml_get() {
  local file="$1" key="$2" default="${3:-}"
  if [[ ! -f "${file}" ]]; then
    echo "${default}"
    return 0
  fi
  python3 - "${file}" "${key}" "${default}" <<'PYEOF'
import sys, yaml
try:
    with open(sys.argv[1]) as f:
        data = yaml.safe_load(f) or {}
    keys = sys.argv[2].split('.')
    val = data
    for k in keys:
        val = val[k]
    print(str(val) if val is not None else sys.argv[3])
except (KeyError, TypeError, FileNotFoundError):
    print(sys.argv[3])
PYEOF
}

# ---------------------------------------------------------------------------
# Step 1: Read pr-pilot.yml for teardown hooks
# ---------------------------------------------------------------------------
log "Step 1/5: Read pr-pilot.yml for hooks"
CONFIG_FILE="${DEPLOY_DIR}/pr-pilot.yml"
PRE_TEARDOWN_CMD=""
COMPOSE_FILE="docker-compose.yml"

if [[ -f "${CONFIG_FILE}" ]]; then
  PRE_TEARDOWN_CMD="$(_yml_get "${CONFIG_FILE}" "hooks.pre_teardown" "")"
  COMPOSE_FILE="$(_yml_get "${CONFIG_FILE}" "compose_file" "docker-compose.yml")"
  log "  pre_teardown = ${PRE_TEARDOWN_CMD:-<none>}"
else
  log "  No pr-pilot.yml found — skipping hooks"
fi

COMPOSE_PATH="${DEPLOY_DIR}/${COMPOSE_FILE}"
ENV_FILE="${DEPLOY_DIR}/.env"

# ---------------------------------------------------------------------------
# Step 2: Run pre_teardown hook
# ---------------------------------------------------------------------------
log "Step 2/5: pre_teardown hook"
if [[ -n "${PRE_TEARDOWN_CMD}" ]]; then
  if [[ -d "${DEPLOY_DIR}" ]]; then
    log "  Running: ${PRE_TEARDOWN_CMD}"
    (cd "${DEPLOY_DIR}" && eval "${PRE_TEARDOWN_CMD}") || warn "  pre_teardown hook returned non-zero (continuing)"
  else
    warn "  Deploy dir ${DEPLOY_DIR} not found — skipping pre_teardown hook"
  fi
else
  log "  No pre_teardown hook defined"
fi

# ---------------------------------------------------------------------------
# Step 3: docker compose down
# ---------------------------------------------------------------------------
log "Step 3/5: docker compose down"
if docker compose -p "${COMPOSE_PROJECT}" ps --quiet 2>/dev/null | grep -q .; then
  COMPOSE_ARGS=(-p "${COMPOSE_PROJECT}")
  if [[ -f "${COMPOSE_PATH}" ]]; then
    COMPOSE_ARGS+=(-f "${COMPOSE_PATH}")
  fi
  if [[ -f "${ENV_FILE}" ]]; then
    COMPOSE_ARGS+=(--env-file "${ENV_FILE}")
  fi
  docker compose "${COMPOSE_ARGS[@]}" down \
    --volumes \
    --remove-orphans \
    --timeout 30 \
    2>&1 \
    && log "  Containers stopped and removed" \
    || warn "  docker compose down exited non-zero (containers may already be gone)"
else
  log "  No running containers found for project ${COMPOSE_PROJECT} — skipping docker compose down"
fi

# ---------------------------------------------------------------------------
# Step 4: Remove Caddy site config and reload
# ---------------------------------------------------------------------------
log "Step 4/5: Remove Caddy site config"
if [[ -f "${SITE_CONF}" ]]; then
  rm -f "${SITE_CONF}"
  log "  Removed ${SITE_CONF}"
else
  log "  Caddy site file not found: ${SITE_CONF} (already removed?)"
fi

if command -v caddy &>/dev/null && [[ -f "${CADDYFILE}" ]]; then
  caddy reload --config "${CADDYFILE}" --force 2>&1 \
    && log "  Caddy reloaded" \
    || warn "  Caddy reload failed (non-fatal)"
else
  warn "  Skipping Caddy reload (binary or Caddyfile not found)"
fi

# ---------------------------------------------------------------------------
# Step 5: Remove deployment directory and dangling images
# ---------------------------------------------------------------------------
log "Step 5/5: Remove deployment directory"
if [[ -d "${DEPLOY_DIR}" ]]; then
  # Safety: ensure we are removing something under the expected parent
  EXPECTED_PARENT="${PR_PILOT_DEPLOY_DIR:-/opt/pr-pilot/deployments}"
  case "${DEPLOY_DIR}" in
    "${EXPECTED_PARENT}"/*)
      rm -rf "${DEPLOY_DIR}"
      log "  Removed ${DEPLOY_DIR}"
      ;;
    *)
      err "SAFETY: DEPLOY_DIR '${DEPLOY_DIR}' is not under '${EXPECTED_PARENT}' — refusing to delete"
      exit 1
      ;;
  esac
else
  log "  Deploy dir ${DEPLOY_DIR} already removed"
fi

# Remove dangling Docker images to reclaim disk space
log "  Pruning dangling images"
docker image prune -f --filter "label=com.docker.compose.project=${COMPOSE_PROJECT}" 2>&1 || true
docker image prune -f 2>&1 | tail -1 || true

log "Teardown complete for ${COMPOSE_PROJECT}"
