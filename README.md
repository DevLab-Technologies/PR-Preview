# pr-pilot

Self-hosted pull request preview deployments. Every PR in your repository gets its own isolated environment, spun up on your own VPS and torn down when the PR closes — no vendor accounts, no per-seat pricing, no data leaving your infrastructure.

---

## Features

- [+] Isolated per-PR environments via Docker Compose
- [+] HMAC-signed webhooks from GitHub Actions — uses ~2 seconds of Actions per event
- [+] Automatic teardown on PR close or merge
- [+] Health-check polling before marking a deployment ready
- [+] Unique subdomain per PR with auto-TLS (e.g. `pr-42-myapp.preview.example.com`)
- [+] Secret injection at deploy time — no secrets in the repo
- [+] Works with any language or framework that runs in Docker
- [+] Dashboard UI to browse live previews and deployment logs
- [+] Lifecycle hooks (pre_build, post_deploy, pre_teardown)
- [+] MIT licensed, fully open source

---

## Architecture

```
  GitHub Actions
  ─────────────
  pull_request event
        |
        |  HMAC-signed POST (~2s)
        v
  +---------------------------------------------+
  |          pr-pilot server (your VPS)          |
  |                                              |
  |  /webhook --> verify signature               |
  |                    |                         |
  |               deploy.sh                      |
  |                    |                         |
  |        +----------v-----------+              |
  |        |   read pr-pilot.yml  |              |
  |        |   copy_files + env   |              |
  |        |   docker compose up  |              |
  |        |   health-check poll  |              |
  |        |   post PR comment    |              |
  |        +----------------------+              |
  |                                              |
  |  Caddy --> pr-42-myapp.preview.example.com   |
  |            auto-TLS, reverse proxy           |
  +----------------------------------------------+
```

---

## Quick Start

### Step 1 — Install pr-pilot on a VPS

```bash
curl -fsSL https://raw.githubusercontent.com/pr-pilot/pr-pilot/main/server/install.sh | bash
```

The installer will prompt for your domain, GitHub token, and dashboard credentials.
It sets up Caddy (auto-TLS), the webhook server, and systemd services.

Or install manually:

```bash
git clone https://github.com/pr-pilot/pr-pilot.git /opt/pr-pilot
cd /opt/pr-pilot/server
bash install.sh
```

### Step 2 — Add wildcard DNS records

Point both the base domain and wildcard to your VPS:

```
Type   Name                        Value
A      preview.example.com         <your-vps-ip>
A      *.preview.example.com       <your-vps-ip>
```

Caddy handles wildcard TLS certificates automatically via Let's Encrypt.

### Step 3 — Add `pr-pilot.yml` to your repository

Place the file at the repository root. A minimal example:

```yaml
version: 1
compose_file: docker-compose.yml
service: web
port: 8000
health_check:
  path: /health/
  retries: 20
  interval: 10
```

See the full [configuration reference](#configuration-reference) and [examples](examples/) for Django, Next.js, and Rails.

### Step 4 — Add the workflow to your repository

**Option A — Reusable workflow (recommended)**

Create `.github/workflows/preview.yml` in your repo:

```yaml
name: Preview

on:
  pull_request:
    types: [opened, synchronize, reopened, closed]

jobs:
  preview:
    uses: pr-pilot/pr-pilot/.github/workflows/pr-preview.yml@v1
    secrets:
      PREVIEW_WEBHOOK_SECRET: ${{ secrets.PREVIEW_WEBHOOK_SECRET }}
      PREVIEW_WEBHOOK_URL: ${{ secrets.PREVIEW_WEBHOOK_URL }}
```

**Option B — Composite action**

```yaml
name: Preview

on:
  pull_request:
    types: [opened, synchronize, reopened, closed]

jobs:
  preview:
    runs-on: ubuntu-latest
    steps:
      - uses: pr-pilot/pr-pilot/action@v1
        with:
          webhook_secret: ${{ secrets.PREVIEW_WEBHOOK_SECRET }}
          webhook_url: ${{ secrets.PREVIEW_WEBHOOK_URL }}
```

Add two repository secrets (`Settings > Secrets and variables > Actions`):

| Secret | Value |
|---|---|
| `PREVIEW_WEBHOOK_SECRET` | The webhook secret shown during install |
| `PREVIEW_WEBHOOK_URL` | `https://preview.example.com` |

---

## Configuration Reference

`pr-pilot.yml` lives at the root of the repository being previewed.

```yaml
# Required. Config schema version. Currently only "1" is supported.
version: 1

# Required. Path to the Docker Compose file used for the preview environment.
compose_file: docker-compose.preview.yml

# Required. Name of the service inside compose_file that serves HTTP traffic.
service: web

# Required. Container port the service listens on.
port: 8000

# Optional. Health check configuration.
health_check:
  path: /health/
  retries: 20
  interval: 10

# Optional. Environment variables injected into .env at deploy time.
# Built-in variables: {{PR_NUMBER}}, {{BRANCH}}, {{COMMIT_SHA}}, {{PREVIEW_DOMAIN}}
env:
  NODE_ENV: preview
  DEBUG: "true"
  DOMAIN_NAME: "{{PREVIEW_DOMAIN}}"

# Optional. Files copied from the pr-pilot server into the repo before build.
# Use this for secrets that must not live in the repository.
copy_files:
  - from: /opt/pr-pilot/secrets/myproject/.env
    to: .env
  - from: /opt/pr-pilot/secrets/myproject/master.key
    to: config/master.key

# Optional. Lifecycle hooks executed in the repo directory.
hooks:
  pre_build: |
    echo "Running before docker compose build"
  post_deploy: |
    docker compose exec -T web python manage.py migrate
  pre_teardown: |
    echo "Running before teardown"
```

### Field summary

| Field | Type | Required | Description |
|---|---|---|---|
| `version` | integer | yes | Config schema version. Use `1`. |
| `compose_file` | string | yes | Path to Docker Compose file, relative to repo root. |
| `service` | string | yes | Compose service name that handles HTTP traffic. |
| `port` | integer | yes | Container port the service binds to. |
| `health_check.path` | string | no | HTTP path polled to verify readiness. Default: `/`. |
| `health_check.retries` | integer | no | Max polling attempts. Default: `10`. |
| `health_check.interval` | integer | no | Seconds between polls. Default: `5`. |
| `env` | map | no | Extra environment variables written to `.env`. Supports `{{VARIABLE}}` templates. |
| `copy_files` | list | no | Host-to-repo file copies executed before compose build. |
| `hooks.pre_build` | string | no | Shell commands run before `docker compose build`. |
| `hooks.post_deploy` | string | no | Shell commands run after containers are up. |
| `hooks.pre_teardown` | string | no | Shell commands run before `docker compose down`. |

---

## Dashboard

The pr-pilot dashboard is available at `https://preview.example.com/`. It lists all active preview environments with direct links, commit SHAs, status badges, and deployment logs.

Manage dashboard users:

```bash
/opt/pr-pilot/server/manage-users.sh add qauser mypassword
/opt/pr-pilot/server/manage-users.sh list
/opt/pr-pilot/server/manage-users.sh remove qauser
```

---

## FAQ

**Q: Does pr-pilot require a GitHub App?**
A: No. It uses standard GitHub Actions webhooks with HMAC verification. A personal access token is only needed to post PR comments and commit statuses.

**Q: How are previews isolated from each other?**
A: Each PR gets its own Docker Compose project with its own containers and named volumes. Ports are allocated dynamically. Caddy proxies to each via unique subdomains.

**Q: What happens when a PR is closed or merged?**
A: The `closed` event triggers teardown: `docker compose down -v`, Caddy route removal, and deployment directory cleanup.

**Q: Can I preview private repositories?**
A: Yes. The server clones the repo using the GitHub token provided during install. The GitHub Actions workflow runs inside the repo's CI context.

**Q: Can multiple repositories share one pr-pilot server?**
A: Yes. Each repository is identified by its full name (`owner/repo`). Subdomains are namespaced: `pr-42-myapp.preview.example.com`.

**Q: How much VPS resources do I need?**
A: Depends on your project. As a baseline: 4 GB RAM / 40 GB disk handles 2-3 concurrent previews for a typical web app.

**Q: How do I rotate the webhook secret?**
A: Update `PR_PILOT_WEBHOOK_SECRET` in `/opt/pr-pilot/config.env`, restart the service, then update the GitHub repo secret. Brief overlap is fine.

---

## License

MIT License. See [LICENSE](LICENSE).
