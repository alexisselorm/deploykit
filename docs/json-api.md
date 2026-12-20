# JSON output

Read-only kit commands accept `--json` so scripts and the TUI do not parse human output.
The contract is versioned by `schema_version` (currently `1`). On success stdout carries
only one JSON document; info, warnings and error lines stay on stderr, and exit codes are
unchanged (`kit check --json` still exits 1 on errors, `kit env diff --json` on differences).
JSON needs `jq` on the machine running the command.

## `kit info --json`

No SSH and no decryption. Describes the manifest, services, discovered env files and every
environment with resolved target fields.

```json
{
  "schema_version": 1,
  "kit_version": "2.6.0",
  "project": "sample-app",
  "compose": "docker-compose.prod.yml",
  "traefik": "external",
  "wait_timeout": 120,
  "services": ["api", "db", "web", "worker"],
  "protected": [],
  "migrate": [{"service": "api", "command": "node dist/migrate.js"}],
  "match": [["env/api.env:INTERNAL_TOKEN", "env/worker.env:API_AUTH_TOKEN"]],
  "allow_missing": [],
  "files": [],
  "env_files": [".env", "env/api.env", "env/worker.env", "env/db.env"],
  "environment": "prod",
  "environments": [
    {
      "name": "prod",
      "server": "shared",
      "dir": "apps/sample-app",
      "host": "vps.example.com",
      "user": "deploy",
      "port": 22,
      "sources": {"host": "manifest", "user": "manifest", "port": "default"}
    }
  ]
}
```

`environment` is the selected `--env` if the manifest has it, else `null`. Each
environment's `sources` names where `host`, `user` and `port` came from: `manifest`,
`VPS_HOST`/`VPS_USER`/`VPS_USERNAME`/`VPS_PORT`, or `default`.

## `kit check --json`

```json
{
  "schema_version": 1,
  "ok": true,
  "project": "sample-app",
  "environment": "prod",
  "kit_version": "2.6.0",
  "errors": [],
  "warnings": ["warning text"],
  "ci_refs": ["v2"]
}
```

Errors are appended even when `ok` is false; exit status is 1 when `errors` is non-empty.
Warnings are also printed to stderr.

## `kit status --json`

Filled from the server's `.kit/remote.sh status --json`.

```json
{
  "schema_version": 1,
  "app": "sample-app",
  "environment": "prod",
  "server": "own",
  "traefik": "external",
  "dir": "/home/deploy/apps/sample-app",
  "current": "sha-aaa",
  "previous": "sha-000",
  "restored": false,
  "interrupted": false,
  "protected": [],
  "services": [
    {
      "name": "api",
      "image": "ghcr.io/example/sample-app/api:latest",
      "running_id": "sha256:..."
    }
  ],
  "registry": ["registry:  can read ghcr.io/example/sample-app/api:latest"],
  "history": ["2026-12-20T00:00:00Z deployed sha-aaa by alexis (ssh)"]
}
```

If the installed server `remote.sh` predates `--json`, the client runs its text status and
returns:

```json
{"schema_version": 1, "fallback": "text", "text": "app: ..."}
```

A deploy with the current kit updates the server script.

## `kit env list --json`

```json
{
  "schema_version": 1,
  "project": "sample-app",
  "environment": "prod",
  "files": [
    {
      "path": "env/api.env",
      "optional": false,
      "present": true,
      "status": "present",
      "keys": [
        {"name": "INTERNAL_TOKEN", "state": "set"},
        {"name": "PUBLIC_SITE_URL", "state": "allowed"}
      ]
    }
  ]
}
```

Key states: `set`, `undocumented` (set but missing from `.example`), `allowed` (missing but
listed under `allow_missing`), `missing`. File status: `present`, `optional_unset`, `missing`.
Values never appear.

## `kit env diff --json`

```json
{
  "schema_version": 1,
  "project": "sample-app",
  "environment": "prod",
  "has_differences": true,
  "files": [
    {
      "path": "env/api.env",
      "status": "present",
      "differences": [{"key": "ONLY_REMOTE", "kind": "only_on_server"}]
    }
  ]
}
```

Difference kinds: `only_in_repo`, `only_on_server`, `differs`. File status can also be
`not_in_repo` or `not_on_server`. Exit status 1 when `has_differences` is true.

## `kit team list --json`

```json
{
  "schema_version": 1,
  "environments": [
    {
      "name": "prod",
      "recipients": [{"name": "alice", "key": "age1..."}]
    }
  ]
}
```

An unnamed key has `"name": null`. A shadowed `.sops.yaml` rule adds an `"error"` string and
an empty recipient list.

## `kit deploy --dry-run --json`

```json
{
  "schema_version": 1,
  "project": "sample-app",
  "app_dir": "/home/deploy/apps/sample-app",
  "recreate": ["sample-app-api"],
  "create": [],
  "unchanged": ["sample-app-db", "sample-app-web", "sample-app-worker"],
  "other": [],
  "protected": [],
  "note": "images are compared as they are on the server now; a deploy pulls first"
}
```

Lists are container names as compose reports them. `--json` without `--dry-run` is refused.
