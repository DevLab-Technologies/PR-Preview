#!/usr/bin/env bash
# uninstall.sh — Completely remove PR-Pilot from this server.
#
# This script:
#   1. Stops and disables the systemd service
#   2. Tears down all active preview deployments
#   3. Removes the Docker network
#   4. Removes /opt/pr-pilot/ and all its contents
#   5. Removes the systemd unit file
#   6. Optionally removes Caddy
#
# Usage: sudo bash uninstall.sh [--force]
#
# --force skips the confirmation prompt.

set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# Colours
# ---------------------------------------------------------------------------
_RED='\033[0;31m'
_YLW='\033[1;33m'
_GRN='\033[0;32m'
_BLD='\033[1m'
_RST='\033[0m'

log()  { echo -e "${_GRN}[+]${_RST} $*"; }
warn() { echo -e "${_YLW}[!]${_RST} $*"; }
err()  { echo -e "${_RED}[x]${_RST} $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Require root
# ---------------------------------------------------------------------------
if [[ "${EUID}" -ne 0 ]]; then
  err "This script must be run as root (use sudo)."
fi

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
INSTALL_DIR="/opt/pr-pilot"
SYSTEMD_UNIT="/etc/systemd/system/pr-pilot.service"
CADDY_SITES_DIR="${INSTALL_DIR}/caddy-sites"
DEPLOY_DIR="${INSTALL_DIR}/deployments"
DATA_DIR="${INSTALL_DIR}/data"
DB_PATH="${DATA_DIR}/pr-pilot.db"

# ---------------------------------------------------------------------------
# Confirmation
# ---------------------------------------------------------------------------
FORCE=false
for arg in "$@"; do
  [[ "${arg}" == "--force" ]] && FORCE=true
done

if [[ "${FORCE}" != "true" ]]; then
  echo -e "${_RED}${_BLD}WARNING: This will permanently remove PR-Pilot and ALL preview deployments.${_RST}"
  echo -e "Installation directory: ${INSTALL_DIR}"
  echo
  echo -n "Type 'yes' to confirm: "
  read -r confirm
  if [[ "${confirm}" != "yes" ]]; then
    echo "Aborted."
    exit 0
  fi
fi

# ---------------------------------------------------------------------------
# Step 1: Stop and disable systemd service
# ---------------------------------------------------------------------------
log "Stopping PR-Pilot service..."
if systemctl is-active --quiet pr-pilot 2>/dev/null; then
  systemctl stop pr-pilot
  log "  Service stopped"
else
  log "  Service was not running"
fi

if systemctl is-enabled --quiet pr-pilot 2>/dev/null; then
  systemctl disable pr-pilot
  log "  Service disabled"
fi

# ---------------------------------------------------------------------------
# Step 2: Tear down all active preview environments
# ---------------------------------------------------------------------------
log "Tearing down active preview deployments..."
if [[ -d "${DEPLOY_DIR}" ]]; then
  shopt -s nullglob
  for subdir in "${DEPLOY_DIR}"/*/; do
    compose_project="$(basename "${subdir}")"
    if docker compose -p "${compose_project}" ps --quiet 2>/dev/null | grep -q .; then
      log "  Stopping ${compose_project}..."
      docker compose -p "${compose_project}" down \
        --volumes --remove-orphans --timeout 20 2>&1 || \
        warn "  docker compose down failed for ${compose_project} (continuing)"
    fi
  done
  shopt -u nullglob
else
  log "  No deployments directory found"
fi

# ---------------------------------------------------------------------------
# Step 3: Remove Docker network
# ---------------------------------------------------------------------------
log "Removing Docker network 'pr-pilot'..."
if docker network ls --format '{{.Name}}' 2>/dev/null | grep -q '^pr-pilot$'; then
  docker network rm pr-pilot 2>/dev/null && log "  Network removed" || warn "  Could not remove network (may have connected containers)"
else
  log "  Network not found"
fi

# Prune any dangling images left by preview builds
log "Pruning dangling Docker images..."
docker image prune -f 2>&1 | tail -1 || true

# ---------------------------------------------------------------------------
# Step 4: Remove Caddy site configs
# ---------------------------------------------------------------------------
log "Removing Caddy site configs..."
if [[ -d "${CADDY_SITES_DIR}" ]]; then
  rm -rf "${CADDY_SITES_DIR}"
  log "  Removed ${CADDY_SITES_DIR}"
fi

# Reload Caddy without the site configs
if command -v caddy &>/dev/null && [[ -f "${INSTALL_DIR}/Caddyfile" ]]; then
  caddy reload --config "${INSTALL_DIR}/Caddyfile" --force 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# Step 5: Remove installation directory
# ---------------------------------------------------------------------------
log "Removing ${INSTALL_DIR}..."
if [[ -d "${INSTALL_DIR}" ]]; then
  rm -rf "${INSTALL_DIR}"
  log "  Removed ${INSTALL_DIR}"
else
  log "  Directory not found (already removed?)"
fi

# ---------------------------------------------------------------------------
# Step 6: Remove systemd unit file
# ---------------------------------------------------------------------------
log "Removing systemd unit..."
if [[ -f "${SYSTEMD_UNIT}" ]]; then
  rm -f "${SYSTEMD_UNIT}"
  systemctl daemon-reload
  log "  Removed ${SYSTEMD_UNIT}"
fi

# ---------------------------------------------------------------------------
# Step 7: Optional — remove Caddy
# ---------------------------------------------------------------------------
echo
echo -n "Remove Caddy (apt remove caddy)? [y/N]: "
read -r remove_caddy
if [[ "${remove_caddy,,}" == "y" ]]; then
  if command -v apt-get &>/dev/null; then
    apt-get remove -y caddy && log "Caddy removed"
  else
    warn "apt not found — uninstall Caddy manually"
  fi
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
echo
log "PR-Pilot has been completely removed from this server."
echo -e "  - Systemd service removed"
echo -e "  - All preview deployments torn down"
echo -e "  - Docker network removed"
echo -e "  - ${INSTALL_DIR} removed"
echo
