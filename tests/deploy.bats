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

@test "second deploy keeps the first as previous" {
  kit deploy --tag sha-aaa
  kit deploy --tag sha-bbb
  [ "$(remote_state current)" = sha-bbb ]
  [ "$(remote_state previous)" = sha-aaa ]
  [ "$(release api previous)" = id-sha-aaa-api ]
}

@test "redeploying identical images does not overwrite previous" {
  kit deploy --tag sha-aaa
  kit deploy --tag sha-bbb
  kit deploy --tag sha-bbb
  [ "$(remote_state previous)" = sha-aaa ]
  [ "$(release api previous)" = id-sha-aaa-api ]
}

@test "unhealthy deploy restores the exact images that were running" {
  kit deploy --tag sha-aaa
  FAIL_BUILD=sha-bad run kit deploy --tag sha-bad
  [ "$status" -ne 0 ]
  [[ $output == *"restored sha-aaa"* ]]
  [ "$(running api)" = id-sha-aaa-api ]
  [ "$(running db)" = id-sha-aaa-db ]
  [ "$(remote_state current)" = sha-aaa ]
}

@test "per-service builds: rollback restores only what changed" {
  FAKE_BUILD=b1 kit deploy
  FAKE_BUILD=b1 FAKE_BUILD_api=b2 kit deploy
  [ "$(running api)" = id-b2-api ]
  [ "$(running web)" = id-b1-web ]
  run kit rollback
  [ "$status" -eq 0 ]
  [ "$(running api)" = id-b1-api ]
  [ "$(running web)" = id-b1-web ]
}

@test "a stack running before deploykit becomes the release to fall back to" {
  for svc in $FAKE_SERVICES; do echo "id-old-$svc" >"$FAKE_DOCKER/running/$svc"; done
  FAIL_BUILD=sha-new run kit deploy --tag sha-new
  [ "$status" -ne 0 ]
  [[ $output == *"restored release running before deploykit"* ]]
  [ "$(running api)" = id-old-api ]
}

@test "unhealthy first deploy reports there is nothing to restore" {
  FAIL_BUILD=sha-bad run kit deploy --tag sha-bad
  [ "$status" -ne 0 ]
  [[ $output == *"no earlier release"* ]]
  [ -z "$(remote_state current)" ]
}

@test "failed migration leaves running containers untouched" {
  kit deploy --tag sha-aaa
  : >"$DOCKER_LOG"
  FAIL_MIGRATION=1 run kit deploy --tag sha-bbb
  [ "$status" -ne 0 ]
  run grep -q ' up ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
  [ "$(running api)" = id-sha-aaa-api ]
}

@test "rollback pins the previous release and swaps the labels" {
  kit deploy --tag sha-aaa
  kit deploy --tag sha-bbb
  run kit rollback
  [ "$status" -eq 0 ]
  [ "$(running api)" = id-sha-aaa-api ]
  [ "$(remote_state current)" = sha-aaa ]
  [ "$(remote_state previous)" = sha-bbb ]
  [ "$(release api current)" = id-sha-aaa-api ]
  [ "$(release api previous)" = id-sha-bbb-api ]
  [ -f "$REMOTE_HOME/apps/sample-app/.kit/pinned.yml" ]
}

@test "the next deploy after a rollback unpins" {
  kit deploy --tag sha-aaa
  kit deploy --tag sha-bbb
  kit rollback
  kit deploy --tag sha-ccc
  [ ! -f "$REMOTE_HOME/apps/sample-app/.kit/pinned.yml" ]
  [ "$(running api)" = id-sha-ccc-api ]
  [ "$(remote_state previous)" = sha-aaa ]
}

@test "rollback without history fails" {
  kit deploy --tag sha-aaa
  run kit rollback
  [ "$status" -ne 0 ]
  [[ $output == *"no previous release"* ]]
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
  [[ $output == *"current:  sha-aaa"* ]]
}
