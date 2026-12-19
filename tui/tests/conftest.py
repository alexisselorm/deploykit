from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
from typing import Any

import pytest

STUB = Path(__file__).with_name("stub_kit.py")

INFO = {
    "schema_version": 1,
    "kit_version": "2.5.1",
    "project": "demo",
    "compose": "docker-compose.prod.yml",
    "traefik": "external",
    "wait_timeout": 120,
    "services": ["api", "web"],
    "protected": [],
    "migrate": [],
    "match": [],
    "allow_missing": [],
    "files": [],
    "env_files": [".env", "env/api.env"],
    "environment": "prod",
    "environments": [
        {
            "name": "prod",
            "server": "own",
            "dir": "apps/demo",
            "host": "vps.example.com",
            "user": "deploy",
            "port": 22,
            "sources": {"host": "manifest", "user": "manifest", "port": "default"},
        },
        {
            "name": "staging",
            "server": "shared",
            "dir": "apps/demo-staging",
            "host": "staging.example.com",
            "user": "deploy",
            "port": 2222,
            "sources": {"host": "manifest", "user": "manifest", "port": "manifest"},
        },
    ],
}

STATUS_PROD = {
    "schema_version": 1,
    "app": "demo",
    "environment": "prod",
    "server": "own",
    "traefik": "external",
    "dir": "/home/deploy/apps/demo",
    "current": "sha-aaa",
    "previous": "sha-old",
    "restored": False,
    "interrupted": False,
    "protected": [],
    "services": [
        {
            "name": "api",
            "image": "ghcr.io/example/demo/api:latest",
            "running_id": "sha256:abcdef0123456789abcdef",
        }
    ],
    "registry": ["registry:  can read ghcr.io/example/demo/api:latest"],
    "history": ["2026-12-20T00:00:00Z deployed sha-aaa by alexis (ssh)"],
}

STATUS_STAGING = {
    **STATUS_PROD,
    "environment": "staging",
    "server": "shared",
    "dir": "/home/deploy/apps/demo-staging",
    "current": "stag-111",
    "previous": "",
    "history": ["2026-12-19T00:00:00Z deployed stag-111 by ci (ci)"],
}

CHECK_OK = {
    "schema_version": 1,
    "ok": True,
    "project": "demo",
    "environment": "prod",
    "kit_version": "2.5.1",
    "errors": [],
    "warnings": ["demo warning"],
    "ci_refs": ["v2"],
}

CHECK_STAGING = {
    **CHECK_OK,
    "environment": "staging",
    "warnings": ["staging warning"],
}

ENV_LIST_PROD = {
    "schema_version": 1,
    "project": "demo",
    "environment": "prod",
    "files": [
        {
            "path": "env/api.env",
            "optional": False,
            "present": True,
            "status": "present",
            "keys": [
                {"name": "API_KEY", "state": "set"},
                {"name": "PUBLIC_URL", "state": "missing"},
            ],
        },
        {
            "path": ".env",
            "optional": False,
            "present": True,
            "status": "present",
            "keys": [{"name": "IMAGE_TAG", "state": "set"}],
        },
    ],
}

ENV_LIST_STAGING = {
    "schema_version": 1,
    "project": "demo",
    "environment": "staging",
    "files": [
        {
            "path": "env/staging.env",
            "optional": False,
            "present": True,
            "status": "present",
            "keys": [{"name": "STAGING_ONLY", "state": "set"}],
        }
    ],
}

TEAM = {
    "schema_version": 1,
    "environments": [
        {
            "name": "prod",
            "recipients": [{"name": "alice", "key": "age1alice"}],
        },
        {
            "name": "staging",
            "recipients": [{"name": None, "key": "age1staging"}],
        },
    ],
}

PLAN = {
    "schema_version": 1,
    "project": "demo",
    "app_dir": "/home/deploy/apps/demo",
    "recreate": ["demo-api"],
    "create": [],
    "unchanged": ["demo-web"],
    "other": [],
    "protected": [],
    "note": "images are compared as they are on the server now; a deploy pulls first",
}

ENV_DIFF_MATCH = {
    "schema_version": 1,
    "project": "demo",
    "environment": "prod",
    "has_differences": False,
    "files": [
        {"path": "env/api.env", "status": "present", "differences": []},
    ],
}


def write_json(path: Path, data: Any) -> None:
    path.write_text(json.dumps(data, indent=2), encoding="utf-8")


@pytest.fixture
def stub_state(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, Any]:
    state = tmp_path / "state"
    state.mkdir()
    write_json(state / "info.json", INFO)
    write_json(state / "status.json", STATUS_PROD)
    write_json(state / "status_staging.json", STATUS_STAGING)
    write_json(state / "check.json", CHECK_OK)
    write_json(state / "check_staging.json", CHECK_STAGING)
    write_json(state / "env_list.json", ENV_LIST_PROD)
    write_json(state / "env_list_staging.json", ENV_LIST_STAGING)
    write_json(state / "team.json", TEAM)
    write_json(state / "plan.json", PLAN)
    write_json(state / "env_diff.json", ENV_DIFF_MATCH)
    (state / "logs.txt").write_text("api-1  | listening on 3000\napi-1  | ready\n", encoding="utf-8")
    os.chmod(STUB, 0o755)
    monkeypatch.setenv("STUB_STATE", str(state))
    project = tmp_path / "project"
    project.mkdir()
    return {"state": state, "project": project, "stub": STUB, "tmp": tmp_path}


def calls(state: dict[str, Any]) -> list[dict[str, Any]]:
    path = state["state"] / "calls.jsonl"
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line]


async def settle(app: Any, pilot: Any, pause: float = 0.05) -> None:
    for _ in range(40):
        await pilot.pause(pause)
        workers = list(app.workers)
        if not workers and not app.busy and app.logs_proc is None:
            return
        try:
            await asyncio.wait_for(app.workers.wait_for_complete(), timeout=0.2)
        except asyncio.TimeoutError:
            pass
    await pilot.pause(pause)
