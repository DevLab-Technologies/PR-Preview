"""
pr-pilot-server.py — Webhook server for PR preview deployments.

Receives GitHub pull_request events, manages isolated Docker Compose
preview environments, and serves a live dashboard with log streaming.
"""

from __future__ import annotations

import asyncio
import hashlib
import hmac
import json
import logging
import os
import re
import sqlite3
import subprocess
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional

import httpx
import uvicorn
from dotenv import load_dotenv
from fastapi import (
    BackgroundTasks,
    FastAPI,
    HTTPException,
    Query,
    Request,
    Response,
)
from fastapi.responses import HTMLResponse, JSONResponse

# ---------------------------------------------------------------------------
# Bootstrap: load .env / config.env from standard install location
# ---------------------------------------------------------------------------
_ENV_PATHS = [
    Path("/opt/pr-pilot/config.env"),
    Path(__file__).parent / "config.env",
    Path(".env"),
]
for _p in _ENV_PATHS:
    if _p.exists():
        load_dotenv(_p)
        break

# ---------------------------------------------------------------------------
# Configuration — all values come from environment, never hard-coded
# ---------------------------------------------------------------------------
DOMAIN: str = os.environ.get("PR_PILOT_DOMAIN", "preview.example.com")
WEBHOOK_SECRET: str = os.environ.get("PR_PILOT_WEBHOOK_SECRET", "")
GITHUB_TOKEN: str = os.environ.get("PR_PILOT_GITHUB_TOKEN", "")
DEPLOY_DIR: Path = Path(os.environ.get("PR_PILOT_DEPLOY_DIR", "/opt/pr-pilot/deployments"))
DATA_DIR: Path = Path(os.environ.get("PR_PILOT_DATA_DIR", "/opt/pr-pilot/data"))
SCRIPTS_DIR: Path = Path(os.environ.get("PR_PILOT_SCRIPTS_DIR", Path(__file__).parent))
CADDY_SITES_DIR: Path = Path(os.environ.get("PR_PILOT_CADDY_SITES_DIR", "/opt/pr-pilot/caddy-sites"))
LOGS_DIR: Path = Path(os.environ.get("PR_PILOT_LOGS_DIR", "/opt/pr-pilot/logs"))
PORT_START: int = int(os.environ.get("PR_PILOT_PORT_START", "10000"))
LOG_LEVEL: str = os.environ.get("PR_PILOT_LOG_LEVEL", "INFO")

DB_PATH: Path = DATA_DIR / "pr-pilot.db"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
logging.basicConfig(
    level=getattr(logging, LOG_LEVEL.upper(), logging.INFO),
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    datefmt="%Y-%m-%dT%H:%M:%S",
)
logger = logging.getLogger("pr-pilot")

# ---------------------------------------------------------------------------
# Database helpers
# ---------------------------------------------------------------------------
_CREATE_TABLE_SQL = """
CREATE TABLE IF NOT EXISTS deployments (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    repo_full_name   TEXT    NOT NULL,
    pr_number        INTEGER NOT NULL,
    branch           TEXT    NOT NULL,
    commit_sha       TEXT    NOT NULL,
    status           TEXT    NOT NULL DEFAULT 'pending',
    preview_url      TEXT,
    compose_project  TEXT    NOT NULL,
    deploy_port      INTEGER NOT NULL,
    pr_title         TEXT,
    created_at       TEXT    NOT NULL,
    updated_at       TEXT    NOT NULL,
    UNIQUE(repo_full_name, pr_number)
)
"""

_CREATE_PORTS_TABLE_SQL = """
CREATE TABLE IF NOT EXISTS allocated_ports (
    port INTEGER PRIMARY KEY
)
"""


def _db_connect() -> sqlite3.Connection:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(DB_PATH))
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    return conn


def _init_db() -> None:
    with _db_connect() as conn:
        conn.execute(_CREATE_TABLE_SQL)
        conn.execute(_CREATE_PORTS_TABLE_SQL)
        conn.commit()
    logger.info("Database initialised at %s", DB_PATH)


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


# ---------------------------------------------------------------------------
# Port allocation
# ---------------------------------------------------------------------------

def allocate_port() -> int:
    """Reserve the next free port >= PORT_START.  Thread-safe via SQLite lock."""
    with _db_connect() as conn:
        used_ports = {row[0] for row in conn.execute("SELECT port FROM allocated_ports")}
        candidate = PORT_START
        while candidate in used_ports:
            candidate += 1
        conn.execute("INSERT INTO allocated_ports (port) VALUES (?)", (candidate,))
        conn.commit()
    return candidate


def release_port(port: int) -> None:
    with _db_connect() as conn:
        conn.execute("DELETE FROM allocated_ports WHERE port = ?", (port,))
        conn.commit()


# ---------------------------------------------------------------------------
# Deployment state helpers
# ---------------------------------------------------------------------------

def upsert_deployment(
    *,
    repo_full_name: str,
    pr_number: int,
    branch: str,
    commit_sha: str,
    status: str,
    preview_url: Optional[str] = None,
    compose_project: str,
    deploy_port: int,
    pr_title: Optional[str] = None,
) -> None:
    now = _now_iso()
    with _db_connect() as conn:
        existing = conn.execute(
            "SELECT id FROM deployments WHERE repo_full_name=? AND pr_number=?",
            (repo_full_name, pr_number),
        ).fetchone()
        if existing:
            conn.execute(
                """UPDATE deployments
                      SET branch=?, commit_sha=?, status=?, preview_url=?,
                          compose_project=?, deploy_port=?, pr_title=?, updated_at=?
                    WHERE repo_full_name=? AND pr_number=?""",
                (
                    branch, commit_sha, status, preview_url,
                    compose_project, deploy_port, pr_title, now,
                    repo_full_name, pr_number,
                ),
            )
        else:
            conn.execute(
                """INSERT INTO deployments
                       (repo_full_name, pr_number, branch, commit_sha, status,
                        preview_url, compose_project, deploy_port, pr_title,
                        created_at, updated_at)
                   VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                (
                    repo_full_name, pr_number, branch, commit_sha, status,
                    preview_url, compose_project, deploy_port, pr_title,
                    now, now,
                ),
            )
        conn.commit()


def update_deployment_status(
    repo_full_name: str,
    pr_number: int,
    status: str,
    preview_url: Optional[str] = None,
) -> None:
    updates = {"status": status, "updated_at": _now_iso()}
    if preview_url is not None:
        updates["preview_url"] = preview_url

    set_clause = ", ".join(f"{k}=?" for k in updates)
    values = list(updates.values()) + [repo_full_name, pr_number]

    with _db_connect() as conn:
        conn.execute(
            f"UPDATE deployments SET {set_clause} WHERE repo_full_name=? AND pr_number=?",
            values,
        )
        conn.commit()


def get_deployment(repo_full_name: str, pr_number: int) -> Optional[sqlite3.Row]:
    with _db_connect() as conn:
        return conn.execute(
            "SELECT * FROM deployments WHERE repo_full_name=? AND pr_number=?",
            (repo_full_name, pr_number),
        ).fetchone()


def list_deployments() -> list[sqlite3.Row]:
    with _db_connect() as conn:
        return conn.execute(
            "SELECT * FROM deployments ORDER BY updated_at DESC"
        ).fetchall()


def delete_deployment(repo_full_name: str, pr_number: int) -> None:
    with _db_connect() as conn:
        conn.execute(
            "DELETE FROM deployments WHERE repo_full_name=? AND pr_number=?",
            (repo_full_name, pr_number),
        )
        conn.commit()


# ---------------------------------------------------------------------------
# Naming helpers
# ---------------------------------------------------------------------------

def _repo_short_name(repo_full_name: str) -> str:
    """org/my-repo -> my-repo"""
    return repo_full_name.split("/")[-1]


def preview_url_for(repo_full_name: str, pr_number: int) -> str:
    repo_name = _repo_short_name(repo_full_name)
    # Sanitise: lowercase, replace non-alphanumeric with '-'
    safe_name = re.sub(r"[^a-z0-9-]", "-", repo_name.lower()).strip("-")
    return f"https://pr-{pr_number}-{safe_name}.{DOMAIN}"


def compose_project_for(repo_full_name: str, pr_number: int) -> str:
    repo_name = _repo_short_name(repo_full_name)
    safe_name = re.sub(r"[^a-z0-9-]", "-", repo_name.lower()).strip("-")
    return f"{safe_name}-pr-{pr_number}"


def deploy_dir_for(repo_full_name: str, pr_number: int) -> Path:
    compose_project = compose_project_for(repo_full_name, pr_number)
    return DEPLOY_DIR / compose_project


def log_path_for(repo_full_name: str, pr_number: int) -> Path:
    compose_project = compose_project_for(repo_full_name, pr_number)
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    return LOGS_DIR / f"{compose_project}.log"


# ---------------------------------------------------------------------------
# GitHub API helpers
# ---------------------------------------------------------------------------

def _github_headers() -> dict[str, str]:
    headers = {
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    }
    if GITHUB_TOKEN:
        headers["Authorization"] = f"Bearer {GITHUB_TOKEN}"
    return headers


async def set_commit_status(
    repo_full_name: str,
    commit_sha: str,
    state: str,       # "pending" | "success" | "failure" | "error"
    description: str,
    target_url: Optional[str] = None,
) -> None:
    url = f"https://api.github.com/repos/{repo_full_name}/statuses/{commit_sha}"
    payload: dict = {
        "state": state,
        "description": description[:140],
        "context": "pr-pilot/preview",
    }
    if target_url:
        payload["target_url"] = target_url

    async with httpx.AsyncClient(timeout=15) as client:
        try:
            resp = await client.post(url, json=payload, headers=_github_headers())
            resp.raise_for_status()
            logger.info("Commit status %s set to %s for %s", commit_sha[:8], state, repo_full_name)
        except httpx.HTTPError as exc:
            logger.warning("Failed to set commit status: %s", exc)


async def post_pr_comment(
    repo_full_name: str,
    pr_number: int,
    body: str,
) -> None:
    url = f"https://api.github.com/repos/{repo_full_name}/issues/{pr_number}/comments"
    async with httpx.AsyncClient(timeout=15) as client:
        try:
            resp = await client.post(url, json={"body": body}, headers=_github_headers())
            resp.raise_for_status()
            logger.info("Posted PR comment on %s#%d", repo_full_name, pr_number)
        except httpx.HTTPError as exc:
            logger.warning("Failed to post PR comment: %s", exc)


# ---------------------------------------------------------------------------
# Script execution
# ---------------------------------------------------------------------------

def _run_script(
    script_path: Path,
    args: list[str],
    log_file: Path,
    env_extra: Optional[dict[str, str]] = None,
) -> subprocess.Popen:
    """Spawn a shell script as a background process with stdout/stderr captured."""
    log_file.parent.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    if env_extra:
        env.update(env_extra)

    fh = open(log_file, "a")  # noqa: WPS515 — intentionally kept open by subprocess
    fh.write(f"\n{'='*60}\n[{_now_iso()}] Starting {script_path.name}\n{'='*60}\n")
    fh.flush()

    proc = subprocess.Popen(
        ["/bin/bash", str(script_path), *args],
        stdout=fh,
        stderr=subprocess.STDOUT,
        env=env,
        start_new_session=True,
    )
    logger.info("Spawned %s (pid=%d) -> %s", script_path.name, proc.pid, log_file)
    return proc


# ---------------------------------------------------------------------------
# Deploy / teardown orchestration
# ---------------------------------------------------------------------------

async def _await_process_and_update_status(
    proc: subprocess.Popen,
    repo_full_name: str,
    pr_number: int,
    commit_sha: str,
    preview_url: str,
    log_file: Path,
) -> None:
    """Wait for deploy subprocess; update DB and GitHub status on completion."""
    loop = asyncio.get_event_loop()
    returncode = await loop.run_in_executor(None, proc.wait)

    if returncode == 0:
        update_deployment_status(repo_full_name, pr_number, "running", preview_url)
        await set_commit_status(
            repo_full_name, commit_sha, "success",
            "Preview environment is ready", preview_url,
        )
        logger.info("Deploy succeeded for %s#%d", repo_full_name, pr_number)
    else:
        update_deployment_status(repo_full_name, pr_number, "failed")
        await set_commit_status(
            repo_full_name, commit_sha, "failure",
            "Preview deployment failed",
        )
        logger.error(
            "Deploy FAILED (rc=%d) for %s#%d — see %s",
            returncode, repo_full_name, pr_number, log_file,
        )


async def deploy_preview(
    repo_full_name: str,
    pr_number: int,
    branch: str,
    commit_sha: str,
    pr_title: str,
    repo_clone_url: str,
) -> None:
    """Allocate resources, persist state, and launch deploy.sh."""
    compose_project = compose_project_for(repo_full_name, pr_number)
    preview_url = preview_url_for(repo_full_name, pr_number)
    deploy_subdir = deploy_dir_for(repo_full_name, pr_number)
    log_file = log_path_for(repo_full_name, pr_number)

    # Reuse existing port if this is a re-deploy
    existing = get_deployment(repo_full_name, pr_number)
    if existing and existing["deploy_port"]:
        deploy_port = existing["deploy_port"]
    else:
        deploy_port = allocate_port()

    upsert_deployment(
        repo_full_name=repo_full_name,
        pr_number=pr_number,
        branch=branch,
        commit_sha=commit_sha,
        status="building",
        preview_url=preview_url,
        compose_project=compose_project,
        deploy_port=deploy_port,
        pr_title=pr_title,
    )

    await set_commit_status(
        repo_full_name, commit_sha, "pending",
        "Building preview environment…",
    )

    deploy_script = SCRIPTS_DIR / "deploy.sh"
    if not deploy_script.exists():
        logger.error("deploy.sh not found at %s", deploy_script)
        update_deployment_status(repo_full_name, pr_number, "failed")
        return

    args = [
        repo_clone_url,
        str(pr_number),
        branch,
        commit_sha,
        str(deploy_port),
        compose_project,
        str(deploy_subdir),
        str(DATA_DIR / "configs" / compose_project),
        DOMAIN,
        GITHUB_TOKEN,
        repo_full_name,
    ]

    proc = _run_script(deploy_script, args, log_file)

    # Monitor in background — do not block the webhook response
    asyncio.create_task(
        _await_process_and_update_status(
            proc, repo_full_name, pr_number, commit_sha, preview_url, log_file,
        )
    )


async def teardown_preview(repo_full_name: str, pr_number: int) -> None:
    """Tear down an existing preview environment."""
    existing = get_deployment(repo_full_name, pr_number)
    if not existing:
        logger.info("No deployment record for %s#%d, skipping teardown", repo_full_name, pr_number)
        return

    compose_project = existing["compose_project"]
    deploy_subdir = deploy_dir_for(repo_full_name, pr_number)
    log_file = log_path_for(repo_full_name, pr_number)
    config_dir = DATA_DIR / "configs" / compose_project

    update_deployment_status(repo_full_name, pr_number, "tearing_down")

    teardown_script = SCRIPTS_DIR / "teardown.sh"
    if not teardown_script.exists():
        logger.error("teardown.sh not found at %s", teardown_script)
        return

    args = [
        str(pr_number),
        compose_project,
        str(deploy_subdir),
        DOMAIN,
        str(config_dir),
    ]

    proc = _run_script(teardown_script, args, log_file)

    # Wait synchronously in a thread pool so we can clean up DB after
    loop = asyncio.get_event_loop()
    returncode = await loop.run_in_executor(None, proc.wait)

    port = existing["deploy_port"]
    if returncode == 0:
        logger.info("Teardown succeeded for %s#%d", repo_full_name, pr_number)
        release_port(port)
        delete_deployment(repo_full_name, pr_number)
    else:
        logger.error("Teardown failed (rc=%d) for %s#%d", returncode, repo_full_name, pr_number)
        update_deployment_status(repo_full_name, pr_number, "teardown_failed")


# ---------------------------------------------------------------------------
# HMAC verification
# ---------------------------------------------------------------------------

def _verify_signature(secret: str, payload: bytes, signature_header: str) -> bool:
    if not secret:
        logger.warning("No webhook secret configured — skipping HMAC check")
        return True
    if not signature_header or not signature_header.startswith("sha256="):
        return False
    expected = "sha256=" + hmac.new(
        secret.encode(), payload, hashlib.sha256
    ).hexdigest()
    return hmac.compare_digest(expected, signature_header)


# ---------------------------------------------------------------------------
# HTML helpers for dashboard and log viewer
# ---------------------------------------------------------------------------

_STATUS_BADGE: dict[str, tuple[str, str]] = {
    "building":        ("#f59e0b", "Building"),
    "running":         ("#10b981", "Running"),
    "failed":          ("#ef4444", "Failed"),
    "tearing_down":    ("#8b5cf6", "Tearing Down"),
    "teardown_failed": ("#ef4444", "Teardown Failed"),
    "pending":         ("#6b7280", "Pending"),
}


def _badge(status: str) -> str:
    color, label = _STATUS_BADGE.get(status, ("#6b7280", status.title()))
    return (
        f'<span style="background:{color};color:#fff;padding:2px 10px;'
        f'border-radius:12px;font-size:0.75rem;font-weight:600;">{label}</span>'
    )


def _dashboard_html(deployments: list[sqlite3.Row]) -> str:
    rows = ""
    for d in deployments:
        url = d["preview_url"] or ""
        link = f'<a href="{url}" target="_blank">{url}</a>' if url else "—"
        logs_url = f"/logs/{d['repo_full_name']}/{d['pr_number']}"
        rows += f"""
        <tr>
          <td><a href="https://github.com/{d['repo_full_name']}" target="_blank">{d['repo_full_name']}</a></td>
          <td><a href="https://github.com/{d['repo_full_name']}/pull/{d['pr_number']}" target="_blank">#{d['pr_number']}</a></td>
          <td title="{d['pr_title'] or ''}">{(d['pr_title'] or '')[:60]}</td>
          <td><code style="font-size:0.8rem">{d['branch']}</code></td>
          <td>{_badge(d['status'])}</td>
          <td>{link}</td>
          <td><a href="{logs_url}">View Logs</a></td>
          <td style="font-size:0.75rem;color:#6b7280">{d['updated_at']}</td>
        </tr>"""

    empty_row = '<tr><td colspan="8" style="text-align:center;color:#9ca3af;padding:2rem">No deployments yet.</td></tr>'

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1"/>
  <title>PR-Pilot Dashboard</title>
  <meta http-equiv="refresh" content="15"/>
  <style>
    *, *::before, *::after {{ box-sizing: border-box; }}
    body {{
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: #f9fafb;
      color: #111827;
    }}
    header {{
      background: #111827;
      color: #f9fafb;
      padding: 1rem 2rem;
      display: flex;
      align-items: center;
      gap: 1rem;
    }}
    header h1 {{ margin: 0; font-size: 1.25rem; font-weight: 700; }}
    header .subtitle {{ font-size: 0.85rem; color: #9ca3af; }}
    main {{ padding: 2rem; }}
    .card {{
      background: #fff;
      border: 1px solid #e5e7eb;
      border-radius: 8px;
      overflow: hidden;
      box-shadow: 0 1px 3px rgba(0,0,0,.06);
    }}
    .card-header {{
      padding: 1rem 1.5rem;
      border-bottom: 1px solid #e5e7eb;
      font-weight: 600;
      font-size: 0.9rem;
      background: #f9fafb;
      display: flex;
      justify-content: space-between;
      align-items: center;
    }}
    .card-header .refresh-note {{
      font-size: 0.75rem;
      color: #9ca3af;
      font-weight: 400;
    }}
    table {{ width: 100%; border-collapse: collapse; }}
    th, td {{
      padding: .75rem 1rem;
      text-align: left;
      border-bottom: 1px solid #f3f4f6;
      font-size: 0.875rem;
    }}
    th {{ background: #f9fafb; color: #6b7280; font-weight: 600; font-size: 0.75rem; text-transform: uppercase; letter-spacing: .05em; }}
    tr:hover td {{ background: #f9fafb; }}
    a {{ color: #2563eb; text-decoration: none; }}
    a:hover {{ text-decoration: underline; }}
    .stats {{ display: flex; gap: 1rem; margin-bottom: 1.5rem; }}
    .stat-card {{
      flex: 1;
      background: #fff;
      border: 1px solid #e5e7eb;
      border-radius: 8px;
      padding: 1rem 1.5rem;
    }}
    .stat-card .number {{ font-size: 2rem; font-weight: 700; color: #111827; }}
    .stat-card .label {{ font-size: 0.8rem; color: #6b7280; margin-top: .25rem; }}
  </style>
</head>
<body>
  <header>
    <div>
      <h1>PR-Pilot</h1>
      <div class="subtitle">Preview Deployment Dashboard</div>
    </div>
  </header>
  <main>
    <div class="stats">
      <div class="stat-card">
        <div class="number">{len(deployments)}</div>
        <div class="label">Total Environments</div>
      </div>
      <div class="stat-card">
        <div class="number">{sum(1 for d in deployments if d['status'] == 'running')}</div>
        <div class="label">Running</div>
      </div>
      <div class="stat-card">
        <div class="number">{sum(1 for d in deployments if d['status'] == 'building')}</div>
        <div class="label">Building</div>
      </div>
      <div class="stat-card">
        <div class="number">{sum(1 for d in deployments if d['status'] == 'failed')}</div>
        <div class="label">Failed</div>
      </div>
    </div>
    <div class="card">
      <div class="card-header">
        Active Deployments
        <span class="refresh-note">Auto-refreshes every 15 seconds</span>
      </div>
      <table>
        <thead>
          <tr>
            <th>Repository</th>
            <th>PR</th>
            <th>Title</th>
            <th>Branch</th>
            <th>Status</th>
            <th>Preview URL</th>
            <th>Logs</th>
            <th>Last Updated</th>
          </tr>
        </thead>
        <tbody>
          {rows if deployments else empty_row}
        </tbody>
      </table>
    </div>
  </main>
</body>
</html>"""


def _log_viewer_html(
    repo_full_name: str,
    pr_number: int,
    deploy_log: str,
    service_logs: dict[str, str],
    active_service: str,
) -> str:
    tab_buttons = ""
    tab_panels = ""

    all_tabs = {"deploy": deploy_log, **service_logs}
    for svc, content in all_tabs.items():
        is_active = svc == active_service
        active_cls = "tab-btn active" if is_active else "tab-btn"
        panel_style = "" if is_active else "display:none"
        escaped = content.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
        tab_buttons += f'<button class="{active_cls}" onclick="showTab(\'{svc}\')">{svc}</button>\n'
        tab_panels += f"""
        <div id="tab-{svc}" class="tab-panel" style="{panel_style}">
          <pre id="pre-{svc}" class="log-pre">{escaped}</pre>
        </div>"""

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1"/>
  <title>Logs: {repo_full_name}#{pr_number}</title>
  <style>
    *, *::before, *::after {{ box-sizing: border-box; }}
    body {{
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: #111827;
      color: #f9fafb;
    }}
    header {{
      background: #1f2937;
      padding: .75rem 1.5rem;
      display: flex;
      align-items: center;
      justify-content: space-between;
      border-bottom: 1px solid #374151;
    }}
    header h1 {{ margin: 0; font-size: 1rem; font-weight: 600; }}
    header a {{ color: #60a5fa; font-size: 0.85rem; text-decoration: none; }}
    .tabs {{ display: flex; gap: .25rem; padding: .75rem 1.5rem; background: #1f2937; border-bottom: 1px solid #374151; flex-wrap: wrap; }}
    .tab-btn {{
      background: #374151;
      color: #d1d5db;
      border: none;
      border-radius: 5px;
      padding: .35rem .85rem;
      cursor: pointer;
      font-size: 0.8rem;
      font-family: monospace;
    }}
    .tab-btn:hover {{ background: #4b5563; }}
    .tab-btn.active {{ background: #2563eb; color: #fff; }}
    .log-pre {{
      margin: 0;
      padding: 1.5rem;
      font-family: "SFMono-Regular", Consolas, monospace;
      font-size: 0.82rem;
      line-height: 1.6;
      white-space: pre-wrap;
      word-break: break-all;
      min-height: calc(100vh - 120px);
      color: #d1fae5;
    }}
    .controls {{
      position: fixed;
      bottom: 1.5rem;
      right: 1.5rem;
      display: flex;
      flex-direction: column;
      gap: .5rem;
    }}
    .controls button {{
      background: #2563eb;
      color: #fff;
      border: none;
      border-radius: 6px;
      padding: .5rem 1rem;
      cursor: pointer;
      font-size: 0.8rem;
    }}
    .controls button:hover {{ background: #1d4ed8; }}
  </style>
</head>
<body>
  <header>
    <h1>Logs — {repo_full_name} #<a href="https://github.com/{repo_full_name}/pull/{pr_number}" target="_blank">{pr_number}</a></h1>
    <a href="/">&larr; Dashboard</a>
  </header>
  <div class="tabs">
    {tab_buttons}
  </div>
  {tab_panels}
  <div class="controls">
    <button onclick="scrollToBottom()">Scroll to Bottom</button>
    <button onclick="location.reload()">Refresh</button>
  </div>
  <script>
    var _active = '{active_service}';
    function showTab(name) {{
      document.querySelectorAll('.tab-panel').forEach(function(p) {{ p.style.display = 'none'; }});
      document.querySelectorAll('.tab-btn').forEach(function(b) {{ b.classList.remove('active'); }});
      document.getElementById('tab-' + name).style.display = '';
      document.querySelectorAll('.tab-btn').forEach(function(b) {{
        if (b.textContent === name) b.classList.add('active');
      }});
      _active = name;
    }}
    function scrollToBottom() {{
      var pre = document.getElementById('pre-' + _active);
      if (pre) pre.scrollIntoView(false);
      window.scrollTo(0, document.body.scrollHeight);
    }}
    // Auto-scroll on load
    scrollToBottom();
  </script>
</body>
</html>"""


# ---------------------------------------------------------------------------
# Application lifecycle
# ---------------------------------------------------------------------------

@asynccontextmanager
async def lifespan(application: FastAPI):
    # Startup
    DEPLOY_DIR.mkdir(parents=True, exist_ok=True)
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    CADDY_SITES_DIR.mkdir(parents=True, exist_ok=True)
    _init_db()
    logger.info(
        "PR-Pilot server starting. Domain=%s, DeployDir=%s, DataDir=%s",
        DOMAIN, DEPLOY_DIR, DATA_DIR,
    )
    yield
    # Shutdown — nothing to close; SQLite connections are short-lived
    logger.info("PR-Pilot server shutting down")


app = FastAPI(title="PR-Pilot Webhook Server", lifespan=lifespan)


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

@app.get("/health", response_class=JSONResponse)
async def health() -> dict:
    """Lightweight health probe — no auth required."""
    return {"status": "ok", "timestamp": _now_iso()}


@app.get("/", response_class=HTMLResponse)
async def dashboard() -> HTMLResponse:
    """Live deployment dashboard (protected by Caddy basic auth upstream)."""
    deployments = list_deployments()
    return HTMLResponse(content=_dashboard_html(deployments))


@app.get("/logs/{repo_owner}/{repo_name}/{pr_number}", response_class=HTMLResponse)
async def view_logs(
    repo_owner: str,
    repo_name: str,
    pr_number: int,
    service: Optional[str] = Query(default=None),
) -> HTMLResponse:
    """
    Log viewer for a deployment.
    The repo_full_name is reconstructed from path segments to support
    the URL pattern /logs/owner/repo/42.
    """
    repo_full_name = f"{repo_owner}/{repo_name}"
    compose_project = compose_project_for(repo_full_name, pr_number)
    log_file = log_path_for(repo_full_name, pr_number)

    deploy_log = log_file.read_text(errors="replace") if log_file.exists() else "(no deploy log yet)"

    # Fetch live container logs from Docker
    service_logs: dict[str, str] = {}
    try:
        result = subprocess.run(
            ["docker", "compose", "-p", compose_project, "ps", "--services"],
            capture_output=True, text=True, timeout=10,
        )
        services = [s.strip() for s in result.stdout.splitlines() if s.strip()]
        for svc in services:
            log_result = subprocess.run(
                ["docker", "compose", "-p", compose_project, "logs", "--tail=500", svc],
                capture_output=True, text=True, timeout=15,
            )
            service_logs[svc] = log_result.stdout or "(no output)"
    except (subprocess.TimeoutExpired, FileNotFoundError):
        pass

    valid_tabs = {"deploy", *service_logs.keys()}
    active_service = service if service and service in valid_tabs else "deploy"

    return HTMLResponse(
        content=_log_viewer_html(
            repo_full_name, pr_number, deploy_log, service_logs, active_service,
        )
    )


@app.post("/webhook")
async def webhook(request: Request, background_tasks: BackgroundTasks) -> JSONResponse:
    """
    Receive GitHub webhook events.
    Verifies HMAC-SHA256 signature before processing.
    """
    payload_bytes = await request.body()
    signature = request.headers.get("X-Hub-Signature-256", "")
    event_type = request.headers.get("X-GitHub-Event", "")

    if not _verify_signature(WEBHOOK_SECRET, payload_bytes, signature):
        logger.warning("Webhook signature mismatch — rejecting request")
        raise HTTPException(status_code=401, detail="Invalid webhook signature")

    # We only process pull_request events
    if event_type != "pull_request":
        return JSONResponse({"ignored": True, "reason": f"event type '{event_type}' not handled"})

    try:
        payload = json.loads(payload_bytes)
    except json.JSONDecodeError:
        raise HTTPException(status_code=400, detail="Invalid JSON payload")

    action = payload.get("action", "")
    pr = payload.get("pull_request", {})
    repo = payload.get("repository", {})

    repo_full_name: str = repo.get("full_name", "")
    pr_number: int = pr.get("number", 0)
    branch: str = pr.get("head", {}).get("ref", "")
    commit_sha: str = pr.get("head", {}).get("sha", "")
    pr_title: str = pr.get("title", "")
    repo_clone_url: str = repo.get("clone_url", "")

    if not all([repo_full_name, pr_number, branch, commit_sha]):
        raise HTTPException(status_code=422, detail="Missing required PR fields")

    logger.info(
        "Webhook: action=%s repo=%s pr=#%d branch=%s sha=%s",
        action, repo_full_name, pr_number, branch, commit_sha[:8],
    )

    if action in ("opened", "synchronize", "reopened"):
        background_tasks.add_task(
            deploy_preview,
            repo_full_name=repo_full_name,
            pr_number=pr_number,
            branch=branch,
            commit_sha=commit_sha,
            pr_title=pr_title,
            repo_clone_url=repo_clone_url,
        )
        return JSONResponse({"status": "deploy_queued", "pr": pr_number})

    if action == "closed":
        background_tasks.add_task(
            teardown_preview,
            repo_full_name=repo_full_name,
            pr_number=pr_number,
        )
        return JSONResponse({"status": "teardown_queued", "pr": pr_number})

    return JSONResponse({"ignored": True, "reason": f"action '{action}' not handled"})


@app.get("/api/deployments", response_class=JSONResponse)
async def api_deployments() -> list[dict]:
    """JSON endpoint for programmatic access to deployment state."""
    rows = list_deployments()
    return [dict(row) for row in rows]


@app.get("/api/deployments/{repo_owner}/{repo_name}/{pr_number}", response_class=JSONResponse)
async def api_deployment_detail(repo_owner: str, repo_name: str, pr_number: int) -> dict:
    repo_full_name = f"{repo_owner}/{repo_name}"
    row = get_deployment(repo_full_name, pr_number)
    if not row:
        raise HTTPException(status_code=404, detail="Deployment not found")
    return dict(row)


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

if __name__ == "__main__":
    uvicorn.run(
        "pr-pilot-server:app",
        host="127.0.0.1",
        port=int(os.environ.get("PR_PILOT_SERVER_PORT", "8765")),
        log_level=LOG_LEVEL.lower(),
        access_log=True,
    )
