# deploykit

Deploys docker-compose projects laid out the way `/dockerize` lays them out: a root `.env`
and `env/<service>.env` files next to `docker-compose.prod.yml`, one app directory per project
on the server, Traefik in front. The kit keeps each environment's env files encrypted in the
repo, replaces `deploy.sh`, and adds release tracking with rollback. The same project deploys
unchanged to a shared VPS or to its own server.

## Install

No checkout needed. The installer downloads the latest release tarball, verifies its
checksum, installs the library in `~/.local/lib/deploykit` and links `kit` into
`~/.local/bin`:

```bash
curl -fsSL https://raw.githubusercontent.com/alexisselorm/deploykit/main/install.sh | sh
sudo apt install age                     # or brew install age
mkdir -p ~/.config/sops/age && age-keygen -o ~/.config/sops/age/keys.txt   # once per machine
```

`--with-deps` also installs the pinned yq and sops (Linux x86_64 or aarch64):

```bash
curl -fsSL https://raw.githubusercontent.com/alexisselorm/deploykit/main/install.sh | sh -s -- --with-deps
```

`--with-tui` also installs the optional terminal UI, `kit-tui` (needs Python 3.11+ and PyPI
access; dependencies install into a private virtualenv with hash-checked requirements):

```bash
curl -fsSL https://raw.githubusercontent.com/alexisselorm/deploykit/main/install.sh | sh -s -- --with-tui
```

Other options (`sh install.sh --help`): `--version VER` pins a release, `--prefix DIR` and
`--bin-dir DIR` move the install, `--from DIR|TARBALL` installs from a local checkout or
release tarball without the network, and `--uninstall` removes an installation. `--force`
replaces a regular file at `bin/kit` instead of refusing. From a checkout:

```bash
./install.sh --from . --prefix "$HOME/.local"    # or: make install PREFIX="$HOME/.local"
make dist                                        # dist/deploykit-$(cat VERSION).tar.gz + .sha256
```

Updating is running the installer again. Uninstalling is
`~/.local/lib/deploykit/install.sh --uninstall --prefix ~/.local`.

Downloads must be `https://` or `file://`. The installer verifies the release's SHA-256
checksum before unpacking, refuses archives that contain links or paths outside the
archive, and does not replace a regular file at `bin/kit` without `--force`. The release
workflow runs the lint and test suite on the tagged tree before it publishes the tarball
and checksum.

Requires bash 4+. The server needs only bash, `docker compose` and `flock`.

## As a library

The installed tree is also a shell library. Sourcing `PREFIX/lib/deploykit/deploykit.sh`
defines `kit`, `deploykit` and a `kit_<command>` function per command. Each call runs in a
subshell with the kit's strict mode, so failures return a non-zero status instead of
exiting your script, and the kit's helper functions do not land in your shell. Flags are
the same as the CLI; `-C DIR` and `--env ENV` may follow the command.

```bash
source ~/.local/lib/deploykit/deploykit.sh
kit_check -C ~/src/sample-app
if kit_deploy -C ~/src/sample-app --env prod --dry-run; then
  kit_deploy -C ~/src/sample-app --env prod
fi
kit_env_list -C ~/src/sample-app --env prod
out=$(kit_status -C ~/src/sample-app)         # stdout can be captured
```

Functions: `kit`, `deploykit`, `kit_check`, `kit_info`, `kit_render`, `kit_deploy`,
`kit_rollback`, `kit_status`, `kit_logs`, `kit_init`, `kit_version`, `kit_env` with
`kit_env_pull|import|diff|list|set|unset|edit`, `kit_team` with
`kit_team_list|add|remove`, `kit_server_traefik`, `kit_ci_known_hosts`, `kit_tui`.

## Terminal UI

`kit-tui` is an optional Textual app over the same installed kit CLI. Start it in a project:

```bash
kit tui                         # or: kit-tui -C ~/src/sample-app --env prod
kit tui --kit-bin ./bin/kit     # run the UI against a checkout
```

Tabs: **Overview** (release, services, registry, history, check issues), **Env files** (key
states; set, unset, edit, diff, pull), **Team** (add, confirmed removal), **Logs** (stream
and stop), **Server** (Traefik install, known hosts). `?` lists keys, `1` to `5` switch tabs,
`]` and `[` switch environments, `F5` refreshes, `d` deploys after a dry-run plan, `r`
rolls back, `q` quits. Every mutation asks for confirmation, one mutating job runs at a
time, and values entered for env set are masked and sent on stdin, never in argv.

The UI calls the installed `kit` binary and never decrypts files or talks SSH itself. The
read-only JSON contract it uses is documented in [docs/json-api.md](docs/json-api.md).


## What a project has

```
docker-compose.prod.yml
.env.example                  # compose-level variables, documented
env/<service>.env.example     # one per env_file in the compose file
deploy/manifest.yml
deploy/<env>/.env.sops        # the server's .env, values encrypted
deploy/<env>/env/<service>.env.sops
.sops.yaml                    # who can decrypt each environment
```

The env files the kit manages are `.env` plus every `env_file` in the compose file. Each one
is stored exactly as the server reads it (comments, quotes, `$$`), with only the values
encrypted, so variable names stay readable in reviews and to `kit check` without the key.
An `env_file` marked `required: false` everywhere it is named is optional: an environment
without its sops file skips it in check and render, as Docker skips the file, and
`kit env set` or `kit env edit` creates it when needed.

```yaml
version: 2
project: sample-app               # names release tags on the server
compose: docker-compose.prod.yml
traefik: external                 # external: joins traefik-public | bundled: compose runs Traefik

migrate:                          # optional; for images that don't migrate at startup
  - service: api
    command: node dist/migrate.js

match:                            # values that must be identical across files
  - [env/api.env:INTERNAL_TOKEN, env/worker.env:API_AUTH_TOKEN]
allow_missing:                    # documented in an .example, deliberately unset in prod
  - env/api.env:PUBLIC_SITE_URL
protected: []                     # services never pulled or recreated (live sessions, terminals)
files: []                         # extra files shipped verbatim
env_files: []                     # extra env files the compose file doesn't name

environments:
  prod:
    server: own                   # own | shared
    dir: apps/sample-app          # default apps/<project>; where the stack already runs
    host: vps.example.com            # wins over VPS_HOST / VPS_USER / VPS_PORT, which only fill gaps
    user: deploy
```

`dir` must be where a live stack already runs: compose names the project after that
directory, and `container_name`s collide if it changes. Unknown keys are refused, so a
manifest written for a newer kit fails loudly on an older one instead of being half-read.
Paths the kit reads or writes in the project (`files`, env files, their `.example` and
`.sops` copies, the compose file, `.kit/render`) may not be or pass through a symlink, so a
committed link cannot point the kit at files outside the project.

## Setting a project up

```bash
kit init --server own --recipient <your age1...> --recipient <ci age1...>
kit env pull                  # encrypt the live server's env files straight into deploy/prod/
kit check                     # compares every env file with its .example
git add deploy .sops.yaml .gitignore && git commit
```

`env pull` streams each file from the server into sops, so no plaintext copy lands on disk.
For a project that has never been deployed, `kit env edit env/api.env` starts from the
`.example`. `init` also un-ignores `deploy/` if a broad `.env.*` rule would hide the
encrypted files, and ignores `.kit/`.

## Day to day

```bash
kit check                                      # e.g. a variable added to .example but not to prod
kit env set env/api.env STRIPE_KEY             # value from stdin or prompt
kit env set env/api.env INTERNAL_TOKEN --generate hex32   # also sets every match partner
kit env edit env/api.env
kit env unset env/api.env OLD_KEY              # also removes its match partners
kit env list                                   # keys per file vs its .example
kit env diff                                   # repo vs server, key names only
```

`env set` writes values the way compose reads them (`$` becomes `$$`) and refuses values
compose would change: line breaks, edge whitespace, a leading quote, whitespace before `#`.

## Team

```bash
kit team add alice age1...                     # alice can decrypt prod; the key is named in deploy/team.yml
kit team add alice --env staging               # reuses the remembered key
kit team list                                  # recipients of every environment, by name
kit team remove alice                          # revoke: take the key off, rotate data keys, list values
```

`.sops.yaml` decides who can decrypt each environment; `deploy/team.yml` only names its keys.
Adding needs your own key to be a recipient already. `remove` re-encrypts every file without
the key and then rotates each file's data key, since the removed person may have kept it; it
refuses to remove the last recipient, and removing `ci` needs `--yes`. The removed key can
still decrypt old commits, so `remove` lists every variable to rotate: at the service that
issued it, or with `kit env set FILE KEY --generate hex32`. Commit it on its own, because
rotating rewrites every value line.

## Deploying

```bash
kit deploy --dry-run          # what would be recreated; changes nothing
kit deploy [--tag TAG] [--env staging]
kit rollback
kit status
kit logs api --since 1h | grep ' 401 '    # also -f, -n/--tail, --until, -t, --no-log-prefix
```

`kit logs` runs `docker compose logs` in the app directory, so it works before the first kit
deploy too. Logs go to stdout and the target line to stderr, so pipes see only logs.

Every command that connects prints its target first, and where each part came from:
`target: deploy@vps.example.com:22 apps/sample-app (host from manifest, ...)`.

A deploy decrypts the env files into a temp dir and uploads them with the compose file to
`.kit/incoming` in the app directory (mode 600). On the server it swaps them in (keeping the
old ones), pulls, runs migrations, and runs `docker compose up -d --wait` without `down`, so
unchanged services keep running. A failed pull, migration or health check puts the previous
files back. `--tag` sets `IMAGE_TAG`; without it the compose file decides, e.g. `latest` from
per-service builds.

Migrations are skipped when every migration's image id and command match the last run that
succeeded, recorded in `.kit/state/migrated`; a failed run is never recorded, so it runs again.
Delete that file to force a run, e.g. after restoring the database from an older backup.
Unused images are pruned in the background once the deploy reports done.

A release is the exact set of images that came up healthy, kept on the server as local tags
`deploykit/<app>:<service>-current` and `-previous`. If health checks fail the kit restores
the current release; `kit rollback` switches to the previous one. Both re-point each service's
own image reference at the release's image, so only services whose image differs are
recreated. A failed deploy restores images and files; `kit rollback` restores images only.
The first deploy of a stack that is already running records it as the release to fall back
to.

Each deploy, failure and rollback appends a line to `.kit/state/history` on the server, ending
`by <name> (ci)` or `by <name> (ssh)`. From CI the name is the GitHub user who started the run
(`GITHUB_TRIGGERING_ACTOR`); from a laptop it is the local part of `git config user.email`,
else the login name, so it is only as trustworthy as that machine. `kit status` shows the last
five lines.

`protected` services are never pulled, recreated or rolled back, only started when missing:
use it for anything holding a live session that a restart would drop. Migrations on a live
stack run with `--no-deps`, so they never restart dependencies. Migration services cannot use
a fixed IP address; `kit check` names another service with the same image.

`--dry-run` uploads a copy to `.kit/dryrun` and deletes it afterwards; the live files and the
kit's installed server files are never replaced. It compares with images already on the
server, so images pushed since the last deploy are only seen after a real deploy pulls them.

Migrations must stay compatible with the previous release: a rollback runs the old code
against the migrated database.

## Registry access

A deploy can log the server in to a private registry for its duration: set
`KIT_REGISTRY_TOKEN` and `KIT_REGISTRY_USER` (and `KIT_REGISTRY`, default `ghcr.io`). The token
reaches the server over the SSH session's stdin and is logged out afterwards, so a CI deploy
leaves no login behind. From a laptop, use a token that can read packages, ideally a classic
token with only `read:packages`:

```bash
KIT_REGISTRY_USER=<you> KIT_REGISTRY_TOKEN=<token> kit deploy
```

`kit status` tries to read one image from each registry host the stack pulls from (public
Docker Hub images are skipped) and says whether the server's login works.

## Shared VPS and own server

Projects use the same compose layout on both: services join the external `traefik-public`
network and route with entrypoint `websecure` and certresolver `letsencrypt`. On a shared VPS
someone else runs that Traefik. On an own server the kit installs it once:

```bash
kit server traefik --email you@example.com
```

It refuses on a shared server or when something already serves port 443. Moving a project
from a shared VPS to its own server:

```bash
kit init --server own --dir apps/<project>     # records the move in the manifest
# point VPS_HOST (or environments.prod.host) and DNS at the new server
kit server traefik --email you@example.com
kit deploy
```

Volumes (databases, uploads) do not move with it; copy them before switching DNS.

`traefik: bundled` is for projects whose compose file runs its own Traefik; they need an own
server.

## From GitHub Actions

Build workflows stay as they are. The deploy job becomes:

```yaml
  deploy:
    needs: build
    if: github.ref == 'refs/heads/main' && github.event_name == 'push'
    permissions:
      contents: read
      packages: read
    uses: alexisselorm/deploykit/.github/workflows/deploy.yml@v2
    with:
      environment: prod
      kit-ref: v2
    secrets: inherit
```

It also takes `action: rollback` and an optional `tag`. Deploys are serialised per repository
and environment. GitHub keeps only the newest waiting run, so a deploy still waiting when a
newer one arrives shows as cancelled ("a newer deploy supersedes a waiting one"); the newer
run deploys a later commit that includes its changes. `kit check` prints the kit version CI runs next to the local one, and fails
if the manifest uses a key that CI's pinned version predates. See [examples/sample-app](examples/sample-app) for per-service workflows
calling a shared `deploy.yml`.

Store these as secrets of the GitHub Environment the job runs in (`gh secret set NAME --env
prod`), not as repository secrets, and limit that Environment's deployment branches to `main`
(Settings → Environments). Any workflow on any branch can read a repository secret, so anyone
who can push a branch could print the server's SSH key and the age key, past every approval
rule.

| Secret | |
|---|---|
| `SOPS_AGE_KEY` | CI's age private key |
| `VPS_SSH_KEY` | private key for the deploy user |
| `VPS_KNOWN_HOSTS` | `kit ci known-hosts \| gh secret set VPS_KNOWN_HOSTS --env prod`, after checking the printed fingerprints |
| `VPS_HOST`, `VPS_USER` or `VPS_USERNAME`, `VPS_PORT` | only used where the manifest has no `host`/`user`/`port` |

The deploy job runs in the GitHub Environment named after the kit environment, so its
approval rules and branch limits apply to every deploy.

## Without the kit

```bash
sops decrypt --input-type dotenv --output-type dotenv deploy/prod/env/api.env.sops > env/api.env
# copy .env, env/*.env and the compose file to the server directory, then there:
docker compose -f docker-compose.prod.yml up -d --wait
```

## Development

```bash
scripts/install-deps.sh --dev ~/.local/bin     # pinned yq, sops, age, shellcheck, bats, parallel
make lint                                      # shellcheck
make test                                      # bats --jobs
make tui-test                                  # pytest; needs textual + pytest first:
# python3 -m pip install --require-hashes -r tui/requirements-dev.txt
make dist                                      # release tarball + .sha256
```

Deploy tests run the real remote script through `ssh` and `docker` stand-ins. Breaking
changes bump the manifest `version` and the major tag (`v2`). CI runs shellcheck, the bats
groups, a package job that builds the release tarball, checks it holds only runtime files,
and smoke-tests install and uninstall from it, and a TUI job that runs pytest and installs
`kit-tui` with `--with-tui`. Pushing a tag `vX.Y.Z` that matches `VERSION` runs `make check`
and the TUI tests, then publishes `deploykit-X.Y.Z.tar.gz` and its `.sha256` on GitHub
Releases, which is what `install.sh` downloads.
