#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_env
  setup_fake_server
}

@test "deploy uploads the bundle privately and records the release" {
  run kit deploy --tag sha-aaa
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$REMOTE_HOME/apps/sample-app/env/api.env")" = 600 ]
  [ "$(remote_state current)" = sha-aaa ]
  [ "$(release api current)" = id-sha-aaa-api ]
}

@test "compose names the project after the directory, never with -p" {
  kit deploy --tag sha-aaa
  run grep -E 'compose .*(-p|--project-name) ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
}

@test "environments.prod.dir puts the app where it already lives" {
  yq -i '.environments.prod.dir = "morehouse"' deploy/manifest.yml
  kit deploy --tag sha-aaa
  [ -f "$REMOTE_HOME/morehouse/.kit/remote.sh" ]
  APP_DIR_REL=morehouse
  [ "$(remote_state current)" = sha-aaa ]
}

@test "server directory cannot escape upwards" {
  yq -i '.environments.prod.dir = "../etc"' deploy/manifest.yml
  run kit deploy --tag sha-aaa
  [ "$status" -eq 1 ]
  [[ $output == *"dir not allowed"* ]]
}

@test "without --tag the compose file decides which images run" {
  run kit deploy
  [ "$status" -eq 0 ]
  run grep -c '^IMAGE_TAG= compose .* up ' "$DOCKER_LOG"
  [ "$output" -ge 1 ]
  [[ $(remote_state current) == "images of "* ]]
}

@test "--tag is refused when the compose file ignores IMAGE_TAG" {
  sed -i 's/:${IMAGE_TAG:-latest}/:latest/' docker-compose.prod.yml
  run kit deploy --tag sha-aaa
  [ "$status" -eq 1 ]
  [[ $output == *"has no effect"* ]]
}

@test "migrations run with the new tag before containers start" {
  kit deploy --tag sha-aaa
  migrate_line=$(grep -n ' run --rm -T api sh -c node dist/migrate.js' "$DOCKER_LOG" | cut -d: -f1)
  up_line=$(grep -n ' up -d --wait' "$DOCKER_LOG" | head -n 1 | cut -d: -f1)
  [ -n "$migrate_line" ] && [ "$migrate_line" -lt "$up_line" ]
  grep -q '^IMAGE_TAG=sha-aaa .* run --rm' "$DOCKER_LOG"
}

@test "registry token goes through stdin, never argv, and is logged out" {
  KIT_REGISTRY_TOKEN=s3cret-token KIT_REGISTRY_USER=someone kit deploy --tag sha-aaa
  grep -qx 'token=s3cret-token' "$DOCKER_LOG"
  run grep -q 's3cret-token' "$REMOTE_HOME/.ssh-argv"
  [ "$status" -ne 0 ]
  grep -q 'logout ghcr.io' "$DOCKER_LOG"
}

@test "a shared server without traefik-public points at its admin" {
  NO_TRAEFIK=1 run kit deploy --tag sha-aaa
  [ "$status" -ne 0 ]
  [[ $output == *"shared server; its Traefik is missing"* ]]
}

@test "an own server without traefik-public points at kit server traefik" {
  yq -i '.environments.prod.server = "own"' deploy/manifest.yml
  NO_TRAEFIK=1 run kit deploy --tag sha-aaa
  [ "$status" -ne 0 ]
  [[ $output == *"kit server traefik --email"* ]]
}

@test "tags that could inject shell are rejected before connecting" {
  run kit deploy --tag 'x;rm -rf ~'
  [ "$status" -eq 1 ]
  [ ! -e "$REMOTE_HOME/.ssh-argv" ]
}

@test "deploy without a server fails before rendering" {
  unset VPS_HOST
  yq -i 'del(.environments.prod.host)' deploy/manifest.yml
  run kit deploy --tag sha-aaa
  [ "$status" -eq 1 ]
  [[ $output == *"no server for prod"* ]]
}

@test "status reports the running release" {
  kit deploy --tag sha-aaa
  run kit status
  [ "$status" -eq 0 ]
  [[ $output == *"current:   sha-aaa"* ]]
}

@test "migrations on a live stack never start or recreate dependencies" {
  kit deploy --tag sha-aaa
  : >"$DOCKER_LOG"
  kit deploy --tag sha-bbb
  grep -q ' run --rm -T --no-deps api ' "$DOCKER_LOG"
}

@test "a redeploy with the same migration image skips migrations" {
  kit deploy --tag sha-aaa
  : >"$DOCKER_LOG"
  run kit deploy --tag sha-aaa
  [ "$status" -eq 0 ]
  [[ $output == *"migrations skipped"* ]]
  run grep -q ' run --rm' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
}

@test "only a change to the migration's own image runs migrations again" {
  FAKE_BUILD_worker=w1 kit deploy --tag sha-aaa
  : >"$DOCKER_LOG"
  FAKE_BUILD_worker=w2 kit deploy --tag sha-aaa
  run grep -q ' run --rm' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
  kit deploy --tag sha-bbb
  grep -q ' run --rm -T --no-deps api ' "$DOCKER_LOG"
}

@test "a failed migration runs again on the next deploy of the same image" {
  kit deploy --tag sha-aaa
  FAIL_MIGRATION=1 run kit deploy --tag sha-bbb
  [ "$status" -ne 0 ]
  : >"$DOCKER_LOG"
  kit deploy --tag sha-bbb
  grep -q ' run --rm -T --no-deps api ' "$DOCKER_LOG"
}

@test "changed migration commands run even with the same image" {
  kit deploy --tag sha-aaa
  yq -i '.migrate[0].command = "node dist/migrate.js --again"' deploy/manifest.yml
  : >"$DOCKER_LOG"
  kit deploy --tag sha-aaa
  grep -q ' run --rm -T --no-deps api sh -c node dist/migrate.js --again' "$DOCKER_LOG"
}

@test "--dry-run reports what would change and changes nothing" {
  FAKE_BUILD=b1 kit deploy
  printf 'changed' | kit env set env/api.env SMTP_PASSWORD
  forget_recreations
  # A dry run compares with images already on the server; place a newer api image there.
  echo id-b2-api >"$FAKE_DOCKER/images/ghcr.io_example_sample-app_api_latest"
  FAKE_BUILD=b1 run kit deploy --dry-run
  [ "$status" -eq 0 ]
  [[ $output == *"recreate:    sample-app-api"* ]]
  [[ $output == *"unchanged:"*"sample-app-web"* ]]
  [ -z "$(recreated)" ]
  [ "$(running api)" = id-b1-api ]
  run grep -q changed "$REMOTE_HOME/apps/sample-app/env/api.env"
  [ "$status" -ne 0 ]
  [ ! -e "$REMOTE_HOME/apps/sample-app/.kit/incoming" ]
}

@test "--dry-run leaves protected services out" {
  yq -i '.protected = ["web"]' deploy/manifest.yml
  FAKE_BUILD=b1 kit deploy
  FAKE_BUILD=b2 run kit deploy --dry-run
  [[ $output == *"protected:   web"* ]]
  [[ $output != *"sample-app-web"* ]]
}

@test "the target and where each part came from are printed before connecting" {
  kit deploy --tag sha-aaa
  run kit status
  [[ $output == *"target: deploy@vps.example.com:22 apps/sample-app (host from manifest, user from manifest, port from default)"* ]]
}

@test "the manifest's host wins over VPS_HOST, with a warning" {
  kit deploy --tag sha-aaa
  VPS_HOST=other.invalid run kit status
  [[ $output == *"VPS_HOST is set but environments.prod.host"*"(vps.example.com) is used"* ]]
  [[ $output == *"target: deploy@vps.example.com"* ]]
}

@test "VPS_HOST fills in when the manifest has no host" {
  yq -i 'del(.environments.prod.host)' deploy/manifest.yml
  kit deploy --tag sha-aaa
  VPS_HOST=ci.invalid run kit status
  [[ $output == *"target: deploy@ci.invalid:22"*"host from VPS_HOST"* ]]
}

@test "a host or user ssh would read as an option is refused before connecting" {
  yq -i '.environments.prod.user = "-oProxyCommand=touch pwned"' deploy/manifest.yml
  run kit status
  [ "$status" -eq 1 ]
  [[ $output == *"invalid SSH user"* ]]
  yq -i '.environments.prod.user = "deploy" | .environments.prod.host = "-oProxyCommand=x"' deploy/manifest.yml
  run kit status
  [ "$status" -eq 1 ]
  [[ $output == *"invalid SSH host"* ]]
  [ ! -e "$REMOTE_HOME/.ssh-argv" ]
}

@test "ssh ends option parsing before the destination" {
  kit deploy --tag sha-aaa
  grep -q -- '-o BatchMode=yes -- deploy@vps.example.com' "$REMOTE_HOME/.ssh-options"
}

@test "status says when the server cannot pull from the registry" {
  kit deploy --tag sha-aaa
  NO_REGISTRY_LOGIN=1 run kit status
  [[ $output == *"registry:  cannot read ghcr.io/example/sample-app/"*"KIT_REGISTRY_TOKEN"* ]]
}

@test "--dry-run never replaces the kit files installed on the server" {
  kit deploy --tag sha-aaa
  kit_dir=$REMOTE_HOME/apps/sample-app/.kit
  echo '# installed' >>"$kit_dir/remote.sh"
  echo '# installed' >>"$kit_dir/plan.env"
  echo 'api	installed' >>"$kit_dir/migrations"
  run kit deploy --dry-run
  [ "$status" -eq 0 ]
  [[ $output == *"recreate:"* ]]
  grep -qx '# installed' "$kit_dir/remote.sh"
  grep -qx '# installed' "$kit_dir/plan.env"
  grep -q 'installed' "$kit_dir/migrations"
  [ ! -e "$kit_dir/dryrun" ]
}

@test "--dry-run works for an app directory given as an absolute path" {
  yq -i ".environments.prod.dir = \"$REMOTE_HOME/abs/sample-app\"" deploy/manifest.yml
  kit deploy --tag sha-aaa
  run kit deploy --dry-run
  [ "$status" -eq 0 ]
  [[ $output == *"project:     sample-app in $REMOTE_HOME/abs/sample-app"* ]]
}

@test "the registry check ignores public images whose tag looks like a port" {
  FAKE_PUBLIC_REFS=1 kit deploy
  FAKE_PUBLIC_REFS=1 run kit status
  [[ $output == *"registry:  no managed service pulls from a registry host"* ]]
  [[ $output != *"can read"* ]]
}

@test "the registry check names the private image it read" {
  kit deploy --tag sha-aaa
  run kit status
  [[ $output == *"registry:  can read ghcr.io/example/sample-app/"* ]]
}

@test "an upload is refused while a deploy holds the lock" {
  kit deploy --tag sha-aaa
  cp "$REMOTE_HOME/apps/sample-app/.kit/migrations" "$BATS_TEST_TMPDIR/migrations-before"
  yq -i '.migrate[0].command = "echo replaced"' deploy/manifest.yml
  exec 8>"$REMOTE_HOME/apps/sample-app/.kit/lock"
  flock -n 8
  run kit deploy --tag sha-bbb
  exec 8>&-
  [ "$status" -eq 1 ]
  [[ $output == *"another deploy or rollback is running"* ]]
  cmp "$REMOTE_HOME/apps/sample-app/.kit/migrations" "$BATS_TEST_TMPDIR/migrations-before"
  [ "$(remote_state current)" = sha-aaa ]
}

@test "a deploy refuses a bundle that another upload replaced before it started" {
  kit deploy --tag sha-aaa
  # Another upload lands between this deploy's upload and its remote run.
  mv "$SHIMS/ssh" "$SHIMS/ssh-real"
  printf '#!/usr/bin/env bash\n[[ $* == *"remote.sh deploy"* ]] && echo other >"$REMOTE_HOME/apps/sample-app/.kit/upload-id"\nexec "%s" "$@"\n' \
    "$SHIMS/ssh-real" >"$SHIMS/ssh"
  chmod +x "$SHIMS/ssh"
  run kit deploy --tag sha-bbb
  [ "$status" -eq 1 ]
  [[ $output == *"another upload replaced this deploy's files"* ]]
  [ "$(remote_state current)" = sha-aaa ]
  run grep -c 'IMAGE_TAG=sha-bbb' "$DOCKER_LOG"
  [ "$output" = 0 ]
}
