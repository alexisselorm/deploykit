# 001 — Team access on sops + age

Status: **Drafted 2026-11-16, building on feat/team-access; each section notes where the build departs from the plan. Open: who-ran-it is self-reported outside CI (§8).**

## 1. Goal

A team of 2–10 people shares one kit project. They can see and change who can decrypt each
environment, see who ran every deploy and rollback, and cut someone off in one command that
also says which secrets to rotate.

Constraints: no new dependency (sops, age, yq only), no hosted service, no new manifest keys
(an older kit in CI refuses unknown keys, `lib/project.sh:88-94`), and an older server
`remote.sh` keeps working.

Success test: a stranger runs `kit team remove bob --env prod`, commits, and afterwards bob's
age key cannot decrypt any current file in `deploy/prod/`, even the data key bob may have kept
is no longer used, and the output lists every key in `deploy/prod/` to rotate.

## 2. Decisions

| Decision | Reason |
|---|---|
| `.sops.yaml` stays the only record of who can decrypt what | sops reads it directly. A second access list would drift. |
| Names live in a new `deploy/team.yml` (`name: age1…`), as a directory only | `.sops.yaml` has no name field, only comments (getsops config-file docs). Comments may not survive a yq round-trip. A separate file needs no manifest key, so older kits ignore it. |
| Revoke = drop the key, then `sops updatekeys`, then `sops rotate -i`, then rotate the values | `updatekeys` keeps the data key. Verified locally on sops 3.13.3: the ciphertext was byte-identical after updatekeys. The SOPS docs give this order. |
| Audit lines are written by `remote.sh` core code, not a hook | Kamal's hook audit can be skipped with `--skip_hooks`. |

## 3. Current state (verified)

| Fact | Where |
|---|---|
| `init` writes one `creation_rules` entry per env, `path_regex ^deploy/<env>/.*\.sops$`, recipients as a comma string | `lib/init.sh:56-65` |
| Changing recipients later is a manual hint: edit `.sops.yaml`, run `sops updatekeys` | `lib/init.sh:62` |
| Age keys are validated as `^age1[0-9a-z]+$` | `lib/init.sh:16` |
| Encrypted path for an env file | `lib/project.sh:73` |
| Every env file kit manages (`.env`, compose `env_file`s, manifest `env_files`) | `lib/project.sh:37-66` |
| Key names are read from encrypted files without the private key | `lib/envfiles.sh:24-26` |
| `env set --generate` already makes new random values and updates `match` partners | `lib/envfiles.sh:380-432` |
| Manifest refuses unknown top-level keys | `lib/project.sh:88-94` |
| Commands are dispatched in `main` | `bin/kit:85-123` |
| History line = UTC timestamp + text, appended on the server | `remote/remote.sh:29` |
| Lines written: deployed, failed (3 forms), rolled back | `remote/remote.sh:242`, `remote/remote.sh:248`, `remote/remote.sh:261-265`, `remote/remote.sh:288` |
| `kit status` shows the last 5 history lines. Nothing else parses the file. | `remote/remote.sh:376` |
| Env vars reach the server through `KIT_REMOTE_PREFIX` on the ssh command | `lib/deploy.sh:41-54` |
| Deploy already uses the prefix for `KIT_UPLOAD_ID` | `lib/deploy.sh:129` |
| CI deploy step has `github.actor` available and runs in a GitHub Environment | repo-root `.github/workflows/deploy.yml`, lines 26 and 79-95 |
| Test helper makes a throwaway age key per test | `tests/helpers.bash:15-17` |

## 4. How the market does it

| Tool | Ships it? | Tier | Source |
|---|---|---|---|
| sops | partial: edit `.sops.yaml`, `updatekeys`, `rotate`, no names | OSS | https://getsops.io/docs/usage/key-management/, 2026-11-16 |
| sopsy (sops wrapper) | yes: `recipient add/remove/list`, names in `.sopsy.yml`, removal does not rotate by itself | OSS | https://docs.rs/crate/sopsy/2.0.0, 2026-11-16 |
| git-crypt | no: cannot revoke | OSS | https://github.com/AGWA/git-crypt, 2026-11-16 |
| Kamal | audit only: `.kamal/app-audit.log` on the server, `[time] [user] [role] message` | OSS | https://kamal-deploy.org/docs/commands/audit/, 2026-11-16 |
| Capistrano | audit only: `revisions.log`, "deployed as release X by user", "user rolled back to release X" | OSS | https://capistranorb.com/documentation/getting-started/structure/, 2026-11-16 |

This is table stakes for a sops wrapper (sopsy has it), and no deploy tool pairs it with a deploy
audit log. Research changed WS3: revoke runs `rotate` itself, and it refuses to remove the last
recipient (sopsy guard). WS2 copies the Kamal and Capistrano line shape, and in CI it uses
`github.triggering_actor`, because `github.actor` stays the same across re-runs (GitHub contexts docs).

## 5. Principles

1. `.sops.yaml` is authoritative for access. `deploy/team.yml` only names keys.
2. No command may leave an environment with zero recipients.
3. Revoke ends with nothing decryptable by the removed key in current files, and says plainly that
   git history still is.
4. Audit lines only append. Old lines stay valid, and nothing parses them.
5. The audit names who *claims* to have run it, and says where the claim came from (`ci` or `ssh`).

## 6. Workstreams

### WS1 — `kit team add | list`

First, because it removes today's manual step and WS3 builds on it.

**Changes**
- New `lib/team.sh`, sourced in `bin/kit` beside the others. Dispatched as `team) …` in
  `bin/kit:85-123`, with lines added to `usage`.
- `kit team add NAME AGE_KEY [--env ENV]`: NAME matches `^[a-z0-9][a-z0-9_-]*$`. The key is
  validated as in `lib/init.sh:16`. It writes `NAME: KEY` to `deploy/team.yml`, refusing a
  name already bound to a different key. The key is appended to the env's `creation_rules[].age`,
  found by the same `path_regex` as `lib/init.sh:57`. Then `sops updatekeys -y --input-type
  dotenv` runs on each existing `deploy/<env>/**/*.sops`. Adding needs a key that can already
  decrypt (sops requires it), and the error says so.
- `kit team add NAME` with no key reuses the key already in `team.yml`, for granting a second env.
- `kit team list`: for each env rule, prints each recipient as `name  age1…`, or
  `(unnamed)  age1…` for keys `init` added before names existed. Not as planned: no `--env`,
  because `--env` defaults to prod and cannot be told apart from "not given"; it lists every env.
- `.sops.yaml` keeps the comma-string form `init` writes, so nothing needs migrating.

**Tests** (`tests/team.bats`)
- add puts the key in the rule and the new key decrypts every file.
- add to staging leaves prod's rule and files untouched.
- add with a malformed key or name fails and changes nothing.
- the same name with a different key is refused.
- list shows names, with `(unnamed)` for keys added by init.

**Off-nominal**: if `updatekeys` fails halfway, some files have the new key and some don't. Not as
planned: `.sops.yaml` is written *first*, because `updatekeys` reads the recipients from it. A
re-run of the same `add` converges, since adding a key that is already listed only re-syncs the
files. It fails loudly and names the files left.

### WS2 — Who ran it, in the history

Second. It is independent of WS1 and small.

**Changes**
- `lib/deploy.sh`: work out `KIT_ACTOR` and `KIT_ACTOR_VIA`. In CI that is
  `GITHUB_TRIGGERING_ACTOR` (falling back to `GITHUB_ACTOR`) with `ci`. Otherwise it is
  `git config user.email`'s local part, or else `whoami`, with `ssh`. Check both against
  `^[A-Za-z0-9._-]{1,64}$`, replacing a bad value with `unknown`. Add them to the
  `KIT_REMOTE_PREFIX` for deploy (`lib/deploy.sh:129`, alongside `KIT_UPLOAD_ID`) and for
  rollback (`lib/deploy.sh:132-137`).
- Not as planned: the workflow is unchanged, because the runner already exports both
  `GITHUB_TRIGGERING_ACTOR` and `GITHUB_ACTOR` as default environment variables.
- `remote/remote.sh:29`: `record` adds ` by <actor> (<via>)` when `KIT_ACTOR` is set. The server
  validates it again with the same regex. The lines at `remote/remote.sh:242-288` stay as they are.

**Tests** (extend `tests/releases.bats`)
- a deploy line ends `by <name> (ssh)`.
- with `GITHUB_ACTIONS=true GITHUB_TRIGGERING_ACTOR=x` it ends `by x (ci)`.
- an actor with spaces or `;` is recorded as `unknown`.
- with no `KIT_ACTOR` (an old kit client), the line is unchanged.

**Off-nominal**: an old server `remote.sh` ignores the variable, and history keeps the old format
until the next deploy uploads the new script. A rollback right after upgrading runs the old
installed script, so its line has no actor. That is acceptable, and the release notes should say so.

### WS3 — `kit team remove` (revoke)

Last, because it relies on WS1's lookups, and its diff is the loudest.

**Changes** (`lib/team.sh`)
- `kit team remove NAME [--env ENV]` resolves the key from `deploy/team.yml`. A raw `age1…` also
  works for unnamed keys.
- It refuses when the key is the env's only recipient (principle 2), and, not as planned, needs
  `--yes` rather than a prompt when NAME is `ci` (CI deploys would break), so it also works without a terminal.
- In order: drop the key from the rule, `sops updatekeys -y` on each env file, then `sops rotate
  -i` on each. Then it prints, per file, the key names from `encrypted_keys`
  (`lib/envfiles.sh:24-26`). It ends with: "bob can still read these values in git history: rotate
  each one at its provider, or with `kit env set FILE KEY --generate …` for values the app owns."
- It removes NAME from `team.yml` only once no env rule still holds the key.
- It warns that `rotate` rewrites every value line, so it should be its own commit, and open
  branches touching these files will conflict.

**Tests**
- after remove, the removed key fails to decrypt every file, and the remaining key still works.
- the ciphertext changed (the data key was rotated, not only updatekeys).
- removing the last recipient is refused and nothing changes.
- removing from staging keeps the name while prod still has it.
- the printed list matches the key names in the env's files.

**Off-nominal**: if it stops between updatekeys and rotate, a re-run must rotate anyway. So rotate
runs every time, even when the key is already gone from the rule.

## 7. Sequencing

WS1 and WS2 can ship in either order. WS3 needs WS1.

## 8. Risks and open questions

| Item | Owner |
|---|---|
| The actor is self-reported for laptop deploys over a shared SSH user. Only CI's `triggering_actor` is trustworthy. A stronger option is the server logging the SSH key fingerprint (needs `ExposeAuthInfo` in sshd), but that touches the server's sshd config. Leave it out unless asked. | project owner |
| Resolved: `sops rotate` kept the IV but the ciphertext changed. With AES-GCM the same plaintext, IV and key always give the same ciphertext, so a changed ciphertext proves a new data key. Reusing an IV under a different key is not a GCM weakness. | — |
| Done: README has a "Team" section, and the manual's "Who can decrypt" and command reference cover `kit team`. | — |

## 9. Out of scope

- Infisical or any hosted secrets backend (option B).
- Rotating secret values automatically. Kit only lists them.
- Per-file access inside one environment (sops `path_regex` could do it, but nobody asked).
- Approval flows (sopsy's join/approve). Use GitHub PR review of the `.sops.yaml` diff instead.
- Pushing deploy events to Slack or the GitHub Deployments API.
