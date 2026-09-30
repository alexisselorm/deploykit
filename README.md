# deploykit

Deploys docker-compose projects to VPSs behind Traefik (shared or solo), with secrets kept
encrypted in each project's repo. A project opts in by following the contract below; the kit
knows nothing about any project's stack.

## Install

```bash
git clone git@github.com:alexisselorm/deploykit.git ~/.deploykit
scripts/install-deps.sh            # pinned yq + sops into ~/.local/bin
sudo apt install age               # or brew install age
ln -s ~/.deploykit/bin/kit ~/.local/bin/kit
```

Requires bash 4+. The server needs only bash, `docker compose` and `flock`.

## Project contract

```
deploy/manifest.yml
deploy/secrets.<env>.sops.yaml     # one per environment, committed
.sops.yaml                         # age recipients per environment, committed
docker-compose.prod.yml            # project root
**/*.env.tmpl                      # committed; rendered files are gitignored
```

```yaml
version: 1
project: sample-app                # lowercase letters, digits, _ and -
mode: shared                       # shared: external traefik-public network; solo: own Traefik
compose: docker-compose.prod.yml   # default

templates:                         # rendered to the same path without .tmpl
  - .env.tmpl
  - env/api.env.tmpl
files:                             # shipped verbatim, e.g. traefik/traefik.yml in solo mode
  - traefik/traefik.yml
migrate:                           # run in order via `compose run <service> sh -c <command>`
  - service: api
    command: node dist/migrate.js

secrets:
  SERVICE_TOKEN: { generate: hex32 }       # hex32 | hex64 | base64-32
  SMTP_PASSWORD: { required: true }
  S3_BUCKET: { optional: true }            # may be empty or absent

deploy:
  dir: apps/sample-app             # prod server directory; default apps/<project>
  wait_timeout: 120

environments:                      # optional; VPS_HOST / VPS_USER / VPS_PORT override
  prod: { host: 203.0.113.10, user: deploy, port: 22 }
  staging: { dir: apps/sample-app-staging }  # default apps/<project>-<env>
```

The server directory is relative to the deploy user's home (or absolute). Compose names the
stack after that directory, as a manual `docker compose` there would, so point `dir` at
wherever a project already runs; otherwise fixed `container_name`s collide with the old stack.

Templates use `${NAME}` only, unquoted. Every name must be declared under `secrets` or be a
builtin: `KIT_PROJECT`, `KIT_ENV`, `KIT_APP` (`project` for prod, `project-env` otherwise).
One secret can appear in any number of templates under any variable names.

The secrets file holds every per-environment value, secret or not (domains, too), so a
project has one place to look.

See [examples/sample-app](examples/sample-app) for a complete shared-mode project.

## Secrets

```bash
age-keygen -o ~/.config/sops/age/keys.txt           # once per machine; sops reads it from there
kit secrets init --recipient <your age1...> --recipient <ci age1...>
kit secrets fill                                    # generates missing `generate` secrets
kit secrets set SMTP_PASSWORD                       # prompts, or reads stdin
kit secrets list                                    # works without the private key
kit secrets edit
kit secrets import server.env --rename POSTGRES_PASSWORD=DB_PASSWORD
kit check                                           # no private key needed
```

`fill` runs on your machine and the result is committed; CI never generates secrets, so a
value does not change between deploys.

Values must be single-line, without leading/trailing whitespace, not start with a quote and
not contain whitespace followed by `#`. `set` refuses anything else, because compose would
silently alter it. `$` is fine; the kit escapes it.

`import` sets every declared key found in an env file, parsed the way compose parses
`env_file` (quotes, inline comments, `$$`), and lists the keys it skipped as undeclared.

Keys per client: give each client project its own CI key, and add the client's key as a
recipient if they should be able to decrypt. To hand a project over or rotate keys, edit
`.sops.yaml` and run `sops updatekeys deploy/secrets.<env>.sops.yaml`.

## Deploying

```bash
kit deploy [--tag sha-1a2b3c4] [--env staging]
kit rollback
kit status
```

A deploy renders into a temp dir, uploads it to the server directory (files mode 600), then
on the server: pulls, runs migrations, `docker compose up -d --wait`. `--tag` sets
`IMAGE_TAG`; without it the compose file decides, e.g. `:latest` from per-service builds.

A release is the exact set of images that came up healthy, kept on the server as local tags
`deploykit/<app>:<service>-current` and `-previous`. If health checks fail, the kit restarts
the `current` images and exits non-zero; `kit rollback` switches to `previous`. Either pins
images through `.kit/pinned.yml` until the next deploy. Only images roll back; env files and
the compose file stay as last uploaded. A failed migration stops before any container is
touched.

The first deploy of a stack that is already running records it as the release to fall back
to, so adopting the kit on a live project is safe.

Migrations must stay compatible with the previous release: an automatic rollback runs the old
code against the already-migrated database.

Private registries: set `KIT_REGISTRY_TOKEN` and `KIT_REGISTRY_USER` (and `KIT_REGISTRY`,
default `ghcr.io`). The token reaches the server over the SSH session's stdin and is logged
out after the run.

### From GitHub Actions

Replace a project's deploy job with a call to
`alexisselorm/deploykit/.github/workflows/deploy.yml@v1` and `secrets: inherit`; build
workflows stay as they are. Pass `tag` only if every image is built with that tag on every
run ([example](examples/sample-app/.github/workflows/build-and-deploy.yml)). Keep `kit-ref`
equal to the ref in `uses:`.

Repository or environment secrets:

| Secret | |
|---|---|
| `DEPLOYKIT_SSH_KEY` | private half of deploykit's read-only deploy key |
| `SOPS_AGE_KEY` | CI's age private key (`AGE-SECRET-KEY-...`) |
| `VPS_SSH_KEY` | private key for the deploy user |
| `VPS_KNOWN_HOSTS` | output of `ssh-keyscan -p <port> <host>`, captured once |
| `VPS_HOST`, `VPS_USER` (or `VPS_USERNAME`), `VPS_PORT` | optional if `environments` in the manifest has them |

The deploy job runs in the GitHub Environment named after the kit environment, so approval
rules and client-specific secrets go there. The caller job must grant `packages: read`.

This repository is private. Repositories owned by the same account can call the workflow
(Settings → Actions → Access is set to "user"); client repositories under other accounts
cannot. The workflow checks out the kit with `DEPLOYKIT_SSH_KEY`, because a caller's
`GITHUB_TOKEN` cannot read another private repository:

```bash
ssh-keygen -t ed25519 -N '' -C deploykit-ci -f deploykit-ci
gh repo deploy-key add deploykit-ci.pub -R alexisselorm/deploykit -t deploykit-ci   # read-only
gh secret set DEPLOYKIT_SSH_KEY -R <owner>/<project> < deploykit-ci                 # per project
```

## Adopting a live project

```bash
scp server:<dir>/.env server:<dir>/env/*.env /tmp/import/      # production values
kit secrets init --recipient <you> --recipient <ci>
kit secrets import /tmp/import/.env                             # repeat per file, --rename as needed
kit secrets fill && kit check && rm -r /tmp/import
kit render && diff <(ssh server cat <dir>/env/api.env) .kit/render/prod/env/api.env
```

The diff should show only comments and ordering before the first `kit deploy`.

## Without the kit

Nothing here is proprietary. To deploy by hand:

```bash
sops decrypt deploy/secrets.prod.sops.yaml     # read values
# write each *.env.tmpl to its .env with those values ($ as $$), copy to the server, then:
docker compose -f docker-compose.prod.yml up -d --wait       # from the server directory
```

## Development

```bash
shellcheck -x bin/kit remote/remote.sh scripts/install-deps.sh tests/helpers.bash
bats tests/
```

Deploy tests run the real remote script through `ssh` and `docker` shims. Breaking changes to
the manifest bump `version`; releases are tagged `v1`, `v1.x.y`.
