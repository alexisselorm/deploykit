#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_secrets
  setup_fake_server
}

@test "deploy uploads the bundle and records the release" {
  run kit deploy --tag sha-aaa
  [ "$status" -eq 0 ]
  [ -f "$REMOTE_HOME/apps/sample-app/env/api.env" ]
  [ "$(stat -c %a "$REMOTE_HOME/apps/sample-app/env/api.env")" = 600 ]
  [ "$(remote_state current)" = sha-aaa ]
  [ -z "$(remote_state previous)" ]
}

@test "migrations run with the new tag before containers start" {
  kit deploy --tag sha-aaa
  migrate_line=$(grep -n ' run --rm -T api sh -c node dist/migrate.js' "$DOCKER_LOG" | cut -d: -f1)
  up_line=$(grep -n ' up -d --wait' "$DOCKER_LOG" | cut -d: -f1)
  [ -n "$migrate_line" ] && [ "$migrate_line" -lt "$up_line" ]
  grep -q '^IMAGE_TAG=sha-aaa .* run --rm' "$DOCKER_LOG"
}

@test "second deploy remembers the first as previous" {
  kit deploy --tag sha-aaa
  kit deploy --tag sha-bbb
  [ "$(remote_state current)" = sha-bbb ]
  [ "$(remote_state previous)" = sha-aaa ]
}

@test "unhealthy deploy rolls back to the running release" {
  kit deploy --tag sha-aaa
  FAIL_TAG=sha-bad run kit deploy --tag sha-bad
  [ "$status" -ne 0 ]
  [[ $output == *"rolled back to sha-aaa"* ]]
  [ "$(remote_state current)" = sha-aaa ]
  grep -q '^IMAGE_TAG=sha-aaa .* up -d --wait' <(tail -n 3 "$DOCKER_LOG")
}

@test "unhealthy first deploy reports there is nothing to roll back to" {
  FAIL_TAG=sha-bad run kit deploy --tag sha-bad
  [ "$status" -ne 0 ]
  [[ $output == *"no earlier release"* ]]
  [ -z "$(remote_state current)" ]
}

@test "failed migration leaves running containers untouched" {
  kit deploy --tag sha-aaa
  : >"$DOCKER_LOG"
  FAIL_MIGRATION=1 run kit deploy --tag sha-bbb
  [ "$status" -ne 0 ]
  run ! grep -q ' up ' "$DOCKER_LOG"
  [ "$(remote_state current)" = sha-aaa ]
}

@test "rollback swaps current and previous" {
  kit deploy --tag sha-aaa
  kit deploy --tag sha-bbb
  run kit rollback
  [ "$status" -eq 0 ]
  [ "$(remote_state current)" = sha-aaa ]
  [ "$(remote_state previous)" = sha-bbb ]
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
  run ! grep -q 's3cret-token' "$REMOTE_HOME/.ssh-argv"
  grep -q 'logout ghcr.io' "$DOCKER_LOG"
}

@test "shared mode refuses a server without traefik-public" {
  NO_TRAEFIK=1 run kit deploy --tag sha-aaa
  [ "$status" -ne 0 ]
  [[ $output == *"traefik-public network does not exist"* ]]
}

@test "tags that could inject shell are rejected before connecting" {
  run kit deploy --tag 'x;rm -rf ~'
  [ "$status" -eq 1 ]
  [ ! -e "$REMOTE_HOME/.ssh-argv" ]
}

@test "deploy without a server fails before rendering" {
  unset VPS_HOST
  yq -i 'del(.environments)' deploy/manifest.yml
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
