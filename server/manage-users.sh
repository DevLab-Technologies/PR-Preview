#!/usr/bin/env bash
# manage-users.sh — Add, remove, and list dashboard basic auth users.
#
# Users are stored in Caddy's basicauth directive inside the main Caddyfile.
# This script modifies a separate users file that is imported by the Caddyfile,
# keeping the main Caddyfile clean.
#
# Usage:
#   manage-users.sh add    <username> [password]   # password prompted if omitted
#   manage-users.sh remove <username>
#   manage-users.sh list
#   manage-users.sh help

set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
INSTALL_DIR="/opt/pr-pilot"
CADDYFILE="${PR_PILOT_CADDYFILE:-${INSTALL_DIR}/Caddyfile}"
USERS_FILE="${INSTALL_DIR}/data/dashboard-users"
CONFIG_ENV="${INSTALL_DIR}/config.env"

# Load config if present
[[ -f "${CONFIG_ENV}" ]] && . "${CONFIG_ENV}"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
log()  { echo "[+] $*"; }
err()  { echo "[x] $*" >&2; exit 1; }
warn() { echo "[!] $*" >&2; }

_require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    err "This script must be run as root (use sudo)."
  fi
}

_require_caddy() {
  if ! command -v caddy &>/dev/null; then
    err "caddy binary not found. Is Caddy installed?"
  fi
}

# ---------------------------------------------------------------------------
# Ensure users file exists and is referenced in Caddyfile
# ---------------------------------------------------------------------------
_ensure_users_file() {
  if [[ ! -f "${USERS_FILE}" ]]; then
    touch "${USERS_FILE}"
    chmod 600 "${USERS_FILE}"
    log "Created users file at ${USERS_FILE}"
  fi
}

# ---------------------------------------------------------------------------
# Reload Caddy
# ---------------------------------------------------------------------------
_reload_caddy() {
  if [[ -f "${CADDYFILE}" ]] && command -v caddy &>/dev/null; then
    caddy reload --config "${CADDYFILE}" --force 2>&1 && log "Caddy reloaded" || warn "Caddy reload failed"
  else
    warn "Skipping Caddy reload (Caddyfile or caddy binary not found)"
  fi
}

# ---------------------------------------------------------------------------
# Add a user
# ---------------------------------------------------------------------------
_add_user() {
  local username="${1:?username is required}"
  local password="${2:-}"

  _require_root
  _require_caddy
  _ensure_users_file

  # Prompt for password if not provided
  if [[ -z "${password}" ]]; then
    echo -n "Password for ${username}: "
    read -rs password
    echo
    echo -n "Confirm password: "
    read -rs password_confirm
    echo
    if [[ "${password}" != "${password_confirm}" ]]; then
      err "Passwords do not match."
    fi
  fi

  if [[ -z "${password}" ]]; then
    err "Password cannot be empty."
  fi

  # Check for duplicate
  if grep -q "^${username} " "${USERS_FILE}" 2>/dev/null; then
    warn "User '${username}' already exists — updating password"
    _remove_user_from_file "${username}"
  fi

  # Hash password using Caddy
  local hashed_pass
  hashed_pass="$(caddy hash-password --plaintext "${password}")"

  echo "${username} ${hashed_pass}" >> "${USERS_FILE}"
  chmod 600 "${USERS_FILE}"

  log "User '${username}' added/updated"
  _update_caddyfile_basicauth
  _reload_caddy
}

# ---------------------------------------------------------------------------
# Remove a user
# ---------------------------------------------------------------------------
_remove_user() {
  local username="${1:?username is required}"

  _require_root
  _ensure_users_file

  if ! grep -q "^${username} " "${USERS_FILE}" 2>/dev/null; then
    err "User '${username}' not found."
  fi

  _remove_user_from_file "${username}"
  log "User '${username}' removed"
  _update_caddyfile_basicauth
  _reload_caddy
}

_remove_user_from_file() {
  local username="$1"
  local tmp
  tmp="$(mktemp)"
  grep -v "^${username} " "${USERS_FILE}" > "${tmp}" || true
  mv "${tmp}" "${USERS_FILE}"
  chmod 600 "${USERS_FILE}"
}

# ---------------------------------------------------------------------------
# List users
# ---------------------------------------------------------------------------
_list_users() {
  _ensure_users_file

  local count
  count="$(wc -l < "${USERS_FILE}" | tr -d ' ')"

  if [[ "${count}" -eq 0 ]]; then
    echo "No dashboard users configured."
    return 0
  fi

  echo "Dashboard users (${count} total):"
  echo "---"
  while IFS=' ' read -r uname _hash; do
    [[ -z "${uname}" ]] && continue
    echo "  ${uname}"
  done < "${USERS_FILE}"
}

# ---------------------------------------------------------------------------
# Rebuild the basicauth block in the Caddyfile from the users file
# ---------------------------------------------------------------------------
_update_caddyfile_basicauth() {
  if [[ ! -f "${CADDYFILE}" ]]; then
    warn "Caddyfile not found at ${CADDYFILE} — skipping basicauth update"
    return 0
  fi

  if [[ ! -f "${USERS_FILE}" ]] || [[ ! -s "${USERS_FILE}" ]]; then
    warn "No users in ${USERS_FILE} — leaving Caddyfile basicauth unchanged"
    return 0
  fi

  # Build the new basicauth block content
  local auth_block="basicauth /* {"$'\n'
  while IFS=' ' read -r uname hashed_pass; do
    [[ -z "${uname}" ]] && continue
    auth_block+="        ${uname} ${hashed_pass}"$'\n'
  done < "${USERS_FILE}"
  auth_block+="    }"

  # Replace the basicauth block in-place using Python (avoids sed portability issues)
  python3 - "${CADDYFILE}" "${auth_block}" <<'PYEOF'
import sys, re

caddyfile_path = sys.argv[1]
new_block = sys.argv[2]

with open(caddyfile_path, 'r') as f:
    content = f.read()

# Match the existing basicauth block (multi-line, from 'basicauth' to closing '}')
pattern = re.compile(r'basicauth /\* \{[^}]*\}', re.DOTALL)
if pattern.search(content):
    updated = pattern.sub(new_block, content)
    with open(caddyfile_path, 'w') as f:
        f.write(updated)
    print(f"Updated basicauth block in {caddyfile_path}")
else:
    print(f"WARNING: No basicauth block found in {caddyfile_path} — manual update may be needed")
PYEOF
}

# ---------------------------------------------------------------------------
# Help
# ---------------------------------------------------------------------------
_usage() {
  cat <<HELP
manage-users.sh — Manage PR-Pilot dashboard users

Usage:
  $(basename "$0") add    <username> [password]   Add or update a user
  $(basename "$0") remove <username>              Remove a user
  $(basename "$0") list                           List all users
  $(basename "$0") help                           Show this help

Examples:
  sudo $(basename "$0") add alice
  sudo $(basename "$0") add bob MySecurePass123
  sudo $(basename "$0") remove alice
  sudo $(basename "$0") list

Users are stored in: ${USERS_FILE}
Caddyfile:           ${CADDYFILE}
HELP
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
COMMAND="${1:-help}"
shift || true

case "${COMMAND}" in
  add)    _add_user "$@" ;;
  remove) _remove_user "$@" ;;
  list)   _list_users ;;
  help|--help|-h) _usage ;;
  *)
    err "Unknown command: '${COMMAND}'. Run '$(basename "$0") help' for usage."
    ;;
esac
