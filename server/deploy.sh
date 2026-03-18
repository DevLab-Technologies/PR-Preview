#!/usr/bin/env bash
# deploy.sh — Clone/update a repo and bring up a Docker Compose preview environment.
#
# Usage:
#   deploy.sh REPO_URL PR_NUMBER BRANCH COMMIT_SHA PORT COMPOSE_PROJECT \
#             DEPLOY_DIR CONFIG_DIR DOMAIN GITHUB_TOKEN GITHUB_REPO
#
# All arguments are positional — callers should never omit any of them.
# Project-specific config is read from pr-pilot.yml inside the cloned repo.

set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
REPO_URL="${1:?REPO_URL is required}"
PR_NUMBER="${2:?PR_NUMBER is required}"
BRANCH="${3:?BRANCH is required}"
COMMIT_SHA="${4:?COMMIT_SHA is required}"
PORT="${5:?PORT is required}"
COMPOSE_PROJECT="${6:?COMPOSE_PROJECT is required}"
DEPLOY_DIR="${7:?DEPLOY_DIR is required}"
CONFIG_DIR="${8:?CONFIG_DIR is required}"
DOMAIN="${9:?DOMAIN is required}"
GITHUB_TOKEN="${10:?GITHUB_TOKEN is required}"
GITHUB_REPO="${11:?GITHUB_REPO is required}"

# Derived values
REPO_NAME="${GITHUB_REPO##*/}"
SAFE_REPO_NAME="$(echo "${REPO_NAME}" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9-' '-' | sed 's/^-//;s/-$//')"
PREVIEW_URL="https://pr-${PR_NUMBER}-${SAFE_REPO_NAME}.${DOMAIN}"
CADDY_SITES_DIR="${PR_PILOT_CADDY_SITES_DIR:-/opt/pr-pilot/caddy-sites}"
CADDYFILE="${PR_PILOT_CADDYFILE:-/opt/pr-pilot/Caddyfile}"
LOG_PREFIX="[deploy][${COMPOSE_PROJECT}]"

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------
log()  { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) ${LOG_PREFIX} INFO  $*"; }
warn() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) ${LOG_PREFIX} WARN  $*" >&2; }
err()  { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) ${LOG_PREFIX} ERROR $*" >&2; }

# ---------------------------------------------------------------------------
# Error trap — mark commit as failed on any unexpected exit
# ---------------------------------------------------------------------------
_on_error() {
  local lineno="$1"
  err "Script failed at line ${lineno}. Setting commit status to failure."
  _set_commit_status "failure" "Preview deployment failed" "" || true
}
trap '_on_error ${LINENO}' ERR

# ---------------------------------------------------------------------------
# GitHub API helpers (pure curl — no external deps)
# ---------------------------------------------------------------------------
_gh_api() {
  # _gh_api METHOD PATH [BODY]
  local method="$1" path="$2" body="${3:-}"
  local url="https://api.github.com${path}"
  local args=(-s -X "${method}" -H "Accept: application/vnd.github+json"
               -H "X-GitHub-Api-Version: 2022-11-28")
  if [[ -n "${GITHUB_TOKEN}" ]]; then
    args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  fi
  if [[ -n "${body}" ]]; then
    args+=(-H "Content-Type: application/json" --data "${body}")
  fi
  curl "${args[@]}" "${url}"
}

_set_commit_status() {
  local state="$1" description="$2" target_url="${3:-}"
  local body
  body="$(printf '{"state":"%s","description":"%s","context":"pr-pilot/preview","target_url":"%s"}' \
    "${state}" "${description}" "${target_url}")"
  _gh_api POST "/repos/${GITHUB_REPO}/statuses/${COMMIT_SHA}" "${body}" > /dev/null || true
}

_post_pr_comment() {
  local body="$1"
  # Escape double-quotes in the body for JSON embedding
  local escaped_body
  escaped_body="$(echo "${body}" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')"
  _gh_api POST "/repos/${GITHUB_REPO}/issues/${PR_NUMBER}/comments" \
    "{\"body\":${escaped_body}}" > /dev/null || true
}

# ---------------------------------------------------------------------------
# Utility: read a key from pr-pilot.yml using Python (avoids yq dependency)
# ---------------------------------------------------------------------------
_yml_get() {
  # _yml_get FILE KEY [DEFAULT]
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

_yml_get_list() {
  # Print list items, one per line
  local file="$1" key="$2"
  if [[ ! -f "${file}" ]]; then
    return 0
  fi
  python3 - "${file}" "${key}" <<'PYEOF'
import sys, yaml
try:
    with open(sys.argv[1]) as f:
        data = yaml.safe_load(f) or {}
    keys = sys.argv[2].split('.')
    val = data
    for k in keys:
        val = val[k]
    if isinstance(val, list):
        for item in val:
            print(item)
except (KeyError, TypeError):
    pass
PYEOF
}

_yml_get_dict() {
  # Print KEY=VALUE lines from a dict node
  local file="$1" key="$2"
  if [[ ! -f "${file}" ]]; then
    return 0
  fi
  python3 - "${file}" "${key}" <<'PYEOF'
import sys, yaml
try:
    with open(sys.argv[1]) as f:
        data = yaml.safe_load(f) or {}
    keys = sys.argv[2].split('.')
    val = data
    for k in keys:
        val = val[k]
    if isinstance(val, dict):
        for k, v in val.items():
            print(f"{k}={v}")
except (KeyError, TypeError):
    pass
PYEOF
}

# ---------------------------------------------------------------------------
# Step 1: Clone or update the repository
# ---------------------------------------------------------------------------
log "Step 1/10: Clone/update repository"
mkdir -p "${DEPLOY_DIR}"

if [[ -d "${DEPLOY_DIR}/.git" ]]; then
  log "  Existing clone found — fetching latest"
  git -C "${DEPLOY_DIR}" fetch --depth 1 origin "${BRANCH}" 2>&1
  git -C "${DEPLOY_DIR}" checkout -f "${COMMIT_SHA}" 2>&1 || \
    git -C "${DEPLOY_DIR}" checkout -f "FETCH_HEAD" 2>&1
  git -C "${DEPLOY_DIR}" clean -fd 2>&1
else
  log "  Fresh clone of branch ${BRANCH}"
  git clone --depth 1 --branch "${BRANCH}" "${REPO_URL}" "${DEPLOY_DIR}" 2>&1
  git -C "${DEPLOY_DIR}" checkout -f "${COMMIT_SHA}" 2>&1 || true
fi

log "  HEAD is now: $(git -C "${DEPLOY_DIR}" rev-parse HEAD)"

# ---------------------------------------------------------------------------
# Step 2: Read pr-pilot.yml config
# ---------------------------------------------------------------------------
log "Step 2/10: Read pr-pilot.yml"
CONFIG_FILE="${DEPLOY_DIR}/pr-pilot.yml"
if [[ -f "${CONFIG_FILE}" ]]; then
  log "  Found pr-pilot.yml"
else
  log "  No pr-pilot.yml found — using defaults"
fi

COMPOSE_FILE="$(_yml_get "${CONFIG_FILE}" "compose_file" "docker-compose.yml")"
HEALTH_PATH="$(_yml_get "${CONFIG_FILE}" "health_check.path" "/health")"
HEALTH_RETRIES="$(_yml_get "${CONFIG_FILE}" "health_check.retries" "30")"
HEALTH_INTERVAL="$(_yml_get "${CONFIG_FILE}" "health_check.interval" "5")"
PRE_BUILD_CMD="$(_yml_get "${CONFIG_FILE}" "hooks.pre_build" "")"
POST_DEPLOY_CMD="$(_yml_get "${CONFIG_FILE}" "hooks.post_deploy" "")"

log "  compose_file   = ${COMPOSE_FILE}"
log "  health_path    = ${HEALTH_PATH}"
log "  health_retries = ${HEALTH_RETRIES}"

# ---------------------------------------------------------------------------
# Step 3: Process copy_files directives (inject server-side secrets)
# ---------------------------------------------------------------------------
log "Step 3/10: Process copy_files"
if [[ -f "${CONFIG_FILE}" && -d "${CONFIG_DIR}" ]]; then
  while IFS= read -r copy_spec; do
    [[ -z "${copy_spec}" ]] && continue
    # Format: "source_path:dest_relative_path"
    src_path="${copy_spec%%:*}"
    dest_rel="${copy_spec##*:}"
    dest_abs="${DEPLOY_DIR}/${dest_rel}"
    if [[ -f "${src_path}" ]]; then
      mkdir -p "$(dirname "${dest_abs}")"
      cp "${src_path}" "${dest_abs}"
      log "  Copied ${src_path} -> ${dest_abs}"
    elif [[ -f "${CONFIG_DIR}/${src_path}" ]]; then
      mkdir -p "$(dirname "${dest_abs}")"
      cp "${CONFIG_DIR}/${src_path}" "${dest_abs}"
      log "  Copied ${CONFIG_DIR}/${src_path} -> ${dest_abs}"
    else
      warn "  copy_files: source not found: ${src_path}"
    fi
  done < <(_yml_get_list "${CONFIG_FILE}" "copy_files")
else
  log "  No copy_files to process"
fi

# ---------------------------------------------------------------------------
# Step 4: Generate .env file
# ---------------------------------------------------------------------------
log "Step 4/10: Generate .env"
ENV_FILE="${DEPLOY_DIR}/.env"

# Built-in variables always provided
cat > "${ENV_FILE}" <<ENVEOF
# Generated by pr-pilot deploy.sh — DO NOT EDIT MANUALLY
PR_NUMBER=${PR_NUMBER}
BRANCH=${BRANCH}
COMMIT_SHA=${COMMIT_SHA}
PREVIEW_DOMAIN=pr-${PR_NUMBER}-${SAFE_REPO_NAME}.${DOMAIN}
PREVIEW_URL=${PREVIEW_URL}
COMPOSE_PROJECT=${COMPOSE_PROJECT}
APP_PORT=${PORT}
ENVEOF

# User-defined env vars from pr-pilot.yml
if [[ -f "${CONFIG_FILE}" ]]; then
  while IFS= read -r kv; do
    [[ -z "${kv}" ]] && continue
    echo "${kv}" >> "${ENV_FILE}"
    log "  env: ${kv%%=*}=***"
  done < <(_yml_get_dict "${CONFIG_FILE}" "env")
fi

log "  .env written to ${ENV_FILE}"

# ---------------------------------------------------------------------------
# Step 5: Verify compose file exists
# ---------------------------------------------------------------------------
log "Step 5/10: Verify compose file"
COMPOSE_PATH="${DEPLOY_DIR}/${COMPOSE_FILE}"
if [[ ! -f "${COMPOSE_PATH}" ]]; then
  err "Compose file not found: ${COMPOSE_PATH}"
  exit 1
fi
log "  Using ${COMPOSE_PATH}"

# ---------------------------------------------------------------------------
# Step 6: Run pre_build hook
# ---------------------------------------------------------------------------
log "Step 6/10: pre_build hook"
if [[ -n "${PRE_BUILD_CMD}" ]]; then
  log "  Running: ${PRE_BUILD_CMD}"
  (cd "${DEPLOY_DIR}" && eval "${PRE_BUILD_CMD}")
else
  log "  No pre_build hook defined"
fi

# ---------------------------------------------------------------------------
# Step 7: docker compose build + up
# ---------------------------------------------------------------------------
log "Step 7/10: docker compose build"
docker compose \
  -p "${COMPOSE_PROJECT}" \
  -f "${COMPOSE_PATH}" \
  --env-file "${ENV_FILE}" \
  build \
  --pull \
  2>&1

log "Step 7/10: docker compose up"
docker compose \
  -p "${COMPOSE_PROJECT}" \
  -f "${COMPOSE_PATH}" \
  --env-file "${ENV_FILE}" \
  up -d \
  --remove-orphans \
  2>&1

log "  Containers started"

# ---------------------------------------------------------------------------
# Step 8: Run post_deploy hook
# ---------------------------------------------------------------------------
log "Step 8/10: post_deploy hook"
if [[ -n "${POST_DEPLOY_CMD}" ]]; then
  log "  Running: ${POST_DEPLOY_CMD}"
  (cd "${DEPLOY_DIR}" && eval "${POST_DEPLOY_CMD}")
else
  log "  No post_deploy hook defined"
fi

# ---------------------------------------------------------------------------
# Step 9: Health check loop
# ---------------------------------------------------------------------------
log "Step 9/10: Health check (${HEALTH_RETRIES} retries, ${HEALTH_INTERVAL}s interval)"
HEALTH_URL="http://127.0.0.1:${PORT}${HEALTH_PATH}"
attempt=0
while [[ ${attempt} -lt ${HEALTH_RETRIES} ]]; do
  attempt=$(( attempt + 1 ))
  http_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${HEALTH_URL}" 2>/dev/null || echo '000')"
  if [[ "${http_code}" =~ ^(200|201|204|301|302)$ ]]; then
    log "  Health check passed on attempt ${attempt} (HTTP ${http_code})"
    break
  fi
  log "  Attempt ${attempt}/${HEALTH_RETRIES}: HTTP ${http_code} — waiting ${HEALTH_INTERVAL}s"
  if [[ ${attempt} -ge ${HEALTH_RETRIES} ]]; then
    err "Health check failed after ${HEALTH_RETRIES} attempts"
    exit 1
  fi
  sleep "${HEALTH_INTERVAL}"
done

# ---------------------------------------------------------------------------
# Step 10: Update Caddy configuration and reload
# ---------------------------------------------------------------------------
log "Step 10/10: Update Caddy config"
mkdir -p "${CADDY_SITES_DIR}"

SITE_CONF="${CADDY_SITES_DIR}/pr-${PR_NUMBER}-${SAFE_REPO_NAME}.caddy"
cat > "${SITE_CONF}" <<CADDYEOF
pr-${PR_NUMBER}-${SAFE_REPO_NAME}.${DOMAIN} {
    reverse_proxy 127.0.0.1:${PORT}
    encode gzip

    log {
        output file /opt/pr-pilot/logs/caddy-pr-${PR_NUMBER}-${SAFE_REPO_NAME}.log {
            roll_size 10mb
            roll_keep 3
        }
    }
}
CADDYEOF

log "  Caddy site config written to ${SITE_CONF}"

if command -v caddy &>/dev/null; then
  caddy reload --config "${CADDYFILE}" --force 2>&1 && log "  Caddy reloaded" || warn "  Caddy reload failed (non-fatal)"
else
  warn "  caddy binary not found — skipping reload"
fi

# ---------------------------------------------------------------------------
# Post result to GitHub
# ---------------------------------------------------------------------------
COMMENT_BODY="## PR-Pilot Preview Deployed

| Field        | Value |
|---|---|
| **Preview URL** | ${PREVIEW_URL} |
| **Branch**      | \`${BRANCH}\` |
| **Commit**      | \`${COMMIT_SHA:0:8}\` |
| **Status**      | Running |

> Deployed by [PR-Pilot](https://github.com/pr-pilot-oss/pr-pilot). Environment will be torn down when this PR is closed."

_post_pr_comment "${COMMENT_BODY}"
_set_commit_status "success" "Preview ready" "${PREVIEW_URL}"

log "Deploy complete. Preview available at ${PREVIEW_URL}"
