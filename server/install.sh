#!/usr/bin/env bash
# install.sh — Interactive installer for PR-Pilot on a fresh VPS.
#
# Supported OS: Debian/Ubuntu (apt-based). For other distros,
# install Docker, Git, Python 3.10+, and Caddy manually, then re-run.
#
# Usage: bash install.sh

set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# Colours and output helpers
# ---------------------------------------------------------------------------
_RED='\033[0;31m'
_GRN='\033[0;32m'
_YLW='\033[1;33m'
_CYN='\033[0;36m'
_BLD='\033[1m'
_RST='\033[0m'

log()     { echo -e "${_GRN}[+]${_RST} $*"; }
warn()    { echo -e "${_YLW}[!]${_RST} $*"; }
err()     { echo -e "${_RED}[x]${_RST} $*" >&2; }
section() { echo -e "\n${_CYN}${_BLD}--- $* ---${_RST}\n"; }
prompt()  { echo -e -n "${_BLD}${1}${_RST} "; }

# ---------------------------------------------------------------------------
# Installation paths
# ---------------------------------------------------------------------------
INSTALL_DIR="/opt/pr-pilot"
SCRIPTS_DIR="${INSTALL_DIR}/server"
VENV_DIR="${INSTALL_DIR}/venv"
CONFIG_ENV="${INSTALL_DIR}/config.env"
DATA_DIR="${INSTALL_DIR}/data"
DEPLOY_DIR="${INSTALL_DIR}/deployments"
CADDY_SITES_DIR="${INSTALL_DIR}/caddy-sites"
LOGS_DIR="${INSTALL_DIR}/logs"
CADDYFILE="${INSTALL_DIR}/Caddyfile"
SYSTEMD_UNIT="/etc/systemd/system/pr-pilot.service"

# ---------------------------------------------------------------------------
# Prerequisite checks
# ---------------------------------------------------------------------------
section "Checking prerequisites"

_check_command() {
  local cmd="$1" label="${2:-$1}"
  if command -v "${cmd}" &>/dev/null; then
    log "${label} found: $(command -v "${cmd}")"
    return 0
  else
    return 1
  fi
}

_require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    err "This installer must be run as root (use sudo)."
    exit 1
  fi
}

_require_root

MISSING_DEPS=()

_check_command docker Docker       || MISSING_DEPS+=(docker)
_check_command git    Git          || MISSING_DEPS+=(git)

# Python 3.10+
PYTHON_BIN=""
for py in python3.12 python3.11 python3.10 python3; do
  if command -v "${py}" &>/dev/null; then
    ver="$("${py}" -c 'import sys; print(sys.version_info[:2])')"
    if "${py}" -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)'; then
      PYTHON_BIN="$(command -v "${py}")"
      log "Python found: ${PYTHON_BIN} (${ver})"
      break
    fi
  fi
done
[[ -z "${PYTHON_BIN}" ]] && MISSING_DEPS+=(python3.10+)

if [[ ${#MISSING_DEPS[@]} -gt 0 ]]; then
  warn "Missing prerequisites: ${MISSING_DEPS[*]}"
  prompt "Attempt to install missing dependencies via apt? [y/N]:"
  read -r install_deps
  if [[ "${install_deps,,}" == "y" ]]; then
    apt-get update -qq
    if [[ " ${MISSING_DEPS[*]} " == *" docker "* ]]; then
      _install_docker
    fi
    if [[ " ${MISSING_DEPS[*]} " == *" git "* ]]; then
      apt-get install -y -qq git
    fi
    if [[ " ${MISSING_DEPS[*]} " == *" python3.10+ "* ]]; then
      apt-get install -y -qq python3 python3-venv python3-pip
    fi
  else
    err "Please install the missing dependencies and re-run the installer."
    exit 1
  fi
fi

_install_docker() {
  log "Installing Docker Engine..."
  apt-get install -y -qq ca-certificates curl gnupg lsb-release
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
    https://download.docker.com/linux/ubuntu \
    $(lsb_release -cs) stable" \
    | tee /etc/apt/sources.list.d/docker.list > /dev/null
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
}

# ---------------------------------------------------------------------------
# Interactive configuration prompts
# ---------------------------------------------------------------------------
section "Configuration"

_prompt_with_default() {
  local varname="$1" question="$2" default="$3"
  prompt "${question} [${default}]:"
  read -r input
  eval "${varname}=\"${input:-${default}}\""
}

_prompt_secret() {
  local varname="$1" question="$2"
  prompt "${question}:"
  read -rs input
  echo
  eval "${varname}=\"${input}\""
}

_generate_secret() {
  python3 -c "import secrets; print(secrets.token_hex(32))"
}

_prompt_with_default DOMAIN \
  "Preview domain (e.g. preview.yourdomain.com — DNS wildcard *.preview.yourdomain.com must point to this server)" \
  "preview.example.com"

echo
log "Webhook secret is used to verify that webhooks come from GitHub."
prompt "Auto-generate webhook secret? [Y/n]:"
read -r gen_secret
if [[ "${gen_secret,,}" != "n" ]]; then
  WEBHOOK_SECRET="$(_generate_secret)"
  log "Generated webhook secret: ${_YLW}${WEBHOOK_SECRET}${_RST}"
  log "Add this to your GitHub repository's webhook settings."
else
  _prompt_secret WEBHOOK_SECRET "Enter webhook secret"
fi

echo
log "A GitHub Personal Access Token is needed to post PR comments and set commit statuses."
log "Scopes required: repo (for private repos) or public_repo (for public repos)."
_prompt_secret GITHUB_TOKEN "GitHub Personal Access Token"

echo
log "Dashboard basic auth — credentials to access the web dashboard."
_prompt_with_default DASHBOARD_USER "Dashboard username" "admin"
_prompt_secret DASHBOARD_PASS "Dashboard password"

echo
_prompt_with_default SERVER_PORT "Internal server port" "8765"

# ---------------------------------------------------------------------------
# Install Caddy
# ---------------------------------------------------------------------------
section "Installing Caddy"

if command -v caddy &>/dev/null; then
  log "Caddy already installed: $(caddy version)"
else
  log "Installing Caddy from official repository..."
  apt-get install -y -qq debian-keyring debian-archive-keyring apt-transport-https curl
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
    | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
    | tee /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -qq
  apt-get install -y -qq caddy
  log "Caddy installed: $(caddy version)"
fi

# ---------------------------------------------------------------------------
# Create directory structure
# ---------------------------------------------------------------------------
section "Creating directory structure"

for dir in "${INSTALL_DIR}" "${SCRIPTS_DIR}" "${DATA_DIR}" "${DATA_DIR}/configs" \
           "${DEPLOY_DIR}" "${CADDY_SITES_DIR}" "${LOGS_DIR}"; do
  mkdir -p "${dir}"
  log "  Created ${dir}"
done
chmod 750 "${INSTALL_DIR}"

# ---------------------------------------------------------------------------
# Copy server files
# ---------------------------------------------------------------------------
section "Installing server files"

SCRIPT_SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for f in pr-pilot-server.py deploy.sh teardown.sh manage-users.sh uninstall.sh requirements.txt; do
  if [[ -f "${SCRIPT_SOURCE_DIR}/${f}" ]]; then
    cp "${SCRIPT_SOURCE_DIR}/${f}" "${SCRIPTS_DIR}/${f}"
    log "  Copied ${f}"
  else
    warn "  ${f} not found in ${SCRIPT_SOURCE_DIR} — skipping"
  fi
done
chmod +x "${SCRIPTS_DIR}"/*.sh 2>/dev/null || true

# ---------------------------------------------------------------------------
# Python virtual environment
# ---------------------------------------------------------------------------
section "Setting up Python environment"
"${PYTHON_BIN}" -m venv "${VENV_DIR}"
"${VENV_DIR}/bin/pip" install --quiet --upgrade pip
if [[ -f "${SCRIPTS_DIR}/requirements.txt" ]]; then
  "${VENV_DIR}/bin/pip" install --quiet -r "${SCRIPTS_DIR}/requirements.txt"
  log "Python dependencies installed"
else
  "${VENV_DIR}/bin/pip" install --quiet fastapi "uvicorn[standard]" python-dotenv pyyaml httpx aiosqlite
  log "Installed default Python dependencies"
fi

# ---------------------------------------------------------------------------
# Write config.env
# ---------------------------------------------------------------------------
section "Writing configuration"
cat > "${CONFIG_ENV}" <<CONFEOF
# PR-Pilot configuration — auto-generated by install.sh
# Edit this file to change settings, then restart: systemctl restart pr-pilot

PR_PILOT_DOMAIN=${DOMAIN}
PR_PILOT_WEBHOOK_SECRET=${WEBHOOK_SECRET}
PR_PILOT_GITHUB_TOKEN=${GITHUB_TOKEN}
PR_PILOT_DEPLOY_DIR=${DEPLOY_DIR}
PR_PILOT_DATA_DIR=${DATA_DIR}
PR_PILOT_SCRIPTS_DIR=${SCRIPTS_DIR}
PR_PILOT_CADDY_SITES_DIR=${CADDY_SITES_DIR}
PR_PILOT_CADDYFILE=${CADDYFILE}
PR_PILOT_LOGS_DIR=${LOGS_DIR}
PR_PILOT_SERVER_PORT=${SERVER_PORT}
PR_PILOT_PORT_START=10000
PR_PILOT_LOG_LEVEL=INFO
CONFEOF
chmod 600 "${CONFIG_ENV}"
log "Configuration written to ${CONFIG_ENV}"

# ---------------------------------------------------------------------------
# Hash dashboard password and write Caddyfile
# ---------------------------------------------------------------------------
section "Configuring Caddy"

HASHED_PASS="$(caddy hash-password --plaintext "${DASHBOARD_PASS}")"
log "Dashboard password hashed"

# Write the main Caddyfile
cat > "${CADDYFILE}" <<CADDYEOF
# PR-Pilot Caddyfile — auto-generated by install.sh
# Managed by pr-pilot; do not edit site blocks directly.
# Add routes above the import statement for custom overrides.

{
    email webmaster@${DOMAIN}
}

# Webhook endpoint — no auth, accessed by GitHub
*.${DOMAIN} {
    tls {
        dns # Wildcard TLS — configure your DNS challenge provider if needed
    }
    # Route /webhook and /health without basic auth
    @public_paths {
        path /webhook /health /health/*
    }
    handle @public_paths {
        reverse_proxy 127.0.0.1:${SERVER_PORT}
    }

    # Dashboard and API — protected by basic auth
    basicauth /* {
        ${DASHBOARD_USER} ${HASHED_PASS}
    }
    reverse_proxy 127.0.0.1:${SERVER_PORT}
}

# Import per-PR preview site configs
import ${CADDY_SITES_DIR}/*.caddy
CADDYEOF

log "Caddyfile written to ${CADDYFILE}"
log "NOTE: Wildcard TLS requires a DNS-01 challenge provider configured in Caddy."
log "      See: https://caddyserver.com/docs/automatic-https#dns-challenge"

# ---------------------------------------------------------------------------
# Docker network
# ---------------------------------------------------------------------------
section "Creating Docker network"
if docker network ls --format '{{.Name}}' | grep -q '^pr-pilot$'; then
  log "Docker network 'pr-pilot' already exists"
else
  docker network create pr-pilot
  log "Docker network 'pr-pilot' created"
fi

# ---------------------------------------------------------------------------
# Systemd service
# ---------------------------------------------------------------------------
section "Creating systemd service"
cat > "${SYSTEMD_UNIT}" <<UNITEOF
[Unit]
Description=PR-Pilot Preview Deployment Server
After=network.target docker.service
Requires=docker.service

[Service]
Type=simple
User=root
WorkingDirectory=${SCRIPTS_DIR}
EnvironmentFile=${CONFIG_ENV}
ExecStart=${VENV_DIR}/bin/python ${SCRIPTS_DIR}/pr-pilot-server.py
Restart=on-failure
RestartSec=5
StandardOutput=journal
StandardError=journal
SyslogIdentifier=pr-pilot

# Security hardening
NoNewPrivileges=yes
ProtectSystem=full
ReadWritePaths=${INSTALL_DIR}

[Install]
WantedBy=multi-user.target
UNITEOF

systemctl daemon-reload
systemctl enable pr-pilot
systemctl start pr-pilot
log "Systemd service created and started"

# Verify it started
sleep 2
if systemctl is-active --quiet pr-pilot; then
  log "pr-pilot service is running"
else
  err "pr-pilot service failed to start. Check logs: journalctl -u pr-pilot -n 50"
fi

# ---------------------------------------------------------------------------
# Print next steps
# ---------------------------------------------------------------------------
section "Installation Complete"

echo -e "${_GRN}${_BLD}PR-Pilot has been installed!${_RST}"
echo
echo -e "${_BLD}Next Steps:${_RST}"
echo
echo -e "  ${_CYN}1. Configure DNS${_RST}"
echo -e "     Create a wildcard A record pointing to this server:"
echo -e "     ${_YLW}*.${DOMAIN}${_RST} -> ${_YLW}$(curl -s ifconfig.me 2>/dev/null || echo '<this-server-ip>')${_RST}"
echo
echo -e "  ${_CYN}2. Configure Caddy wildcard TLS${_RST}"
echo -e "     Edit ${CADDYFILE} to add your DNS challenge provider."
echo -e "     See: https://caddyserver.com/docs/automatic-https#dns-challenge"
echo -e "     After editing: ${_YLW}caddy reload --config ${CADDYFILE}${_RST}"
echo
echo -e "  ${_CYN}3. Add GitHub Secrets to your repositories${_RST}"
echo -e "     ${_YLW}PR_PILOT_WEBHOOK_URL${_RST}   = https://${DOMAIN}/webhook"
echo -e "     ${_YLW}PR_PILOT_WEBHOOK_SECRET${_RST} = ${WEBHOOK_SECRET}"
echo
echo -e "  ${_CYN}4. Add a GitHub Actions workflow to your repo${_RST}"
echo -e "     See the example in the pr-pilot documentation."
echo
echo -e "  ${_CYN}5. Add pr-pilot.yml to your repository${_RST}"
echo
cat <<'EXAMPLEEOF'
     # Example pr-pilot.yml (add to root of your project repo):
     compose_file: docker-compose.yml
     health_check:
       path: /health
       retries: 30
       interval: 5
     hooks:
       pre_build: echo "Building..."
       post_deploy: python manage.py migrate --run-syncdb
     env:
       DEBUG: "False"
       DATABASE_URL: sqlite:///db.sqlite3
     copy_files:
       - .env.production:.env
EXAMPLEEOF
echo
echo -e "  ${_CYN}Dashboard${_RST}: https://${DOMAIN}"
echo -e "  ${_CYN}Webhook URL${_RST}: https://${DOMAIN}/webhook"
echo -e "  ${_CYN}Health check${_RST}: https://${DOMAIN}/health"
echo
echo -e "  ${_CYN}Useful commands${_RST}:"
echo -e "    journalctl -u pr-pilot -f          # Follow server logs"
echo -e "    systemctl restart pr-pilot          # Restart server"
echo -e "    ${SCRIPTS_DIR}/manage-users.sh list # Manage dashboard users"
echo -e "    ${SCRIPTS_DIR}/uninstall.sh         # Remove everything"
echo
