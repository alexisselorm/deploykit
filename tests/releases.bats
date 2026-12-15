#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_env
  setup_fake_server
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

@test "rollback restores the previous release and swaps the labels" {
  kit deploy --tag sha-aaa
  kit deploy --tag sha-bbb
  run kit rollback
  [ "$status" -eq 0 ]
  [ "$(running api)" = id-sha-aaa-api ]
  [ "$(remote_state current)" = sha-aaa ]
  [ "$(remote_state previous)" = sha-bbb ]
  [ "$(release api current)" = id-sha-aaa-api ]
  [ "$(release api previous)" = id-sha-bbb-api ]
  [ -f "$REMOTE_HOME/apps/sample-app/.kit/state/restored" ]
}

@test "the next deploy after a rollback pulls fresh images again" {
  kit deploy --tag sha-aaa
  kit deploy --tag sha-bbb
  kit rollback
  kit deploy --tag sha-ccc
  [ ! -f "$REMOTE_HOME/apps/sample-app/.kit/state/restored" ]
  [ "$(running api)" = id-sha-ccc-api ]
  [ "$(remote_state previous)" = sha-aaa ]
}

@test "rollback without history fails" {
  kit deploy --tag sha-aaa
  run kit rollback
  [ "$status" -ne 0 ]
  [[ $output == *"no previous release"* ]]
}

@test "restoring after a failed deploy recreates only the services that changed" {
  FAKE_BUILD=b1 kit deploy
  forget_recreations
  FAKE_BUILD=b1 FAKE_BUILD_api=bad FAIL_BUILD=bad run kit deploy
  [ "$status" -ne 0 ]
  [ "$(running api)" = id-b1-api ]
  [ "$(recreated | sort | uniq | tr '\n' ' ')" = "api " ]
}

@test "rollback recreates only the services that differ between releases" {
  FAKE_BUILD=b1 kit deploy
  FAKE_BUILD=b1 FAKE_BUILD_api=b2 kit deploy
  forget_recreations
  kit rollback
  [ "$(running api)" = id-b1-api ]
  [ "$(recreated | tr '\n' ' ')" = "api " ]
}

@test "protected services are never pulled or recreated" {
  yq -i '.protected = ["web"]' deploy/manifest.yml
  FAKE_BUILD=b1 kit deploy
  [ "$(running web)" = id-b1-web ]
  forget_recreations
  FAKE_BUILD=b2 kit deploy
  [ "$(running web)" = id-b1-web ]
  [ "$(running api)" = id-b2-api ]
  run grep -x web "$FAKE_DOCKER/pulled"
  [ "$status" -ne 0 ]
  FAKE_BUILD=b2 FAKE_BUILD_api=bad FAIL_BUILD=bad run kit deploy
  kit rollback
  run grep -x web "$FAKE_DOCKER/recreated"
  [ "$status" -ne 0 ]
}

@test "a failed migration puts the previous env files back" {
  seed_remote_app
  kit deploy --tag sha-aaa
  printf 'changed-password' | kit env set env/api.env SMTP_PASSWORD
  FAIL_MIGRATION=1 run kit deploy --tag sha-bbb
  [ "$status" -ne 0 ]
  [[ $output == *"files restored, running containers untouched"* ]]
  grep -qx 'SMTP_PASSWORD=sm$$tp#pass' "$REMOTE_HOME/apps/sample-app/env/api.env"
  [ ! -e "$REMOTE_HOME/apps/sample-app/.kit/incoming" ]
}

@test "a failed health check puts the previous env files back" {
  kit deploy --tag sha-aaa
  printf 'changed-password' | kit env set env/api.env SMTP_PASSWORD
  FAIL_BUILD=sha-bad run kit deploy --tag sha-bad
  [ "$status" -ne 0 ]
  grep -qx 'SMTP_PASSWORD=sm$$tp#pass' "$REMOTE_HOME/apps/sample-app/env/api.env"
}

@test "files that a failed deploy added are removed again" {
  kit deploy --tag sha-aaa
  mkdir -p traefik && echo 'x: 1' >traefik/extra.yml
  yq -i '.files = ["traefik/extra.yml"]' deploy/manifest.yml
  FAIL_MIGRATION=1 run kit deploy --tag sha-bbb
  [ ! -e "$REMOTE_HOME/apps/sample-app/traefik/extra.yml" ]
}

last_history() { tail -n 1 "$REMOTE_HOME/$APP_DIR_REL/.kit/state/history"; }

@test "history names who deployed from a laptop" {
  git config user.email alice@example.com
  GITHUB_ACTIONS= kit deploy --tag sha-aaa
  [[ $(last_history) == *"deployed sha-aaa by alice (ssh)" ]]
}

@test "history names who started the CI run, and who rolled back" {
  GITHUB_ACTIONS=true GITHUB_ACTOR=alice kit deploy --tag sha-aaa
  GITHUB_ACTIONS=true GITHUB_ACTOR=alice kit deploy --tag sha-bbb
  GITHUB_ACTIONS=true GITHUB_ACTOR=alice GITHUB_TRIGGERING_ACTOR=bob kit rollback
  [[ $(last_history) == *"rolled back to sha-aaa by bob (ci)" ]]
}

@test "an actor name that is not plain text is recorded as unknown" {
  # The runner sets GITHUB_TRIGGERING_ACTOR itself; clear it to reach the GITHUB_ACTOR fallback.
  GITHUB_ACTIONS=true GITHUB_TRIGGERING_ACTOR= GITHUB_ACTOR='x;touch pwned' kit deploy --tag sha-aaa
  [[ $(last_history) == *"by unknown (ci)" ]]
  [ ! -e "$REMOTE_HOME/pwned" ]
}

@test "the server ignores an actor it was sent unvalidated, and old clients send none" {
  kit deploy --tag sha-aaa
  kit deploy --tag sha-bbb
  (cd "$REMOTE_HOME/$APP_DIR_REL" && HOME=$REMOTE_HOME KIT_ACTOR='a b' KIT_ACTOR_VIA=ssh bash .kit/remote.sh rollback) 2>/dev/null
  [[ $(last_history) == *"rolled back to sha-aaa" ]]
}

live_api_env() { cat "$REMOTE_HOME/$APP_DIR_REL/env/api.env"; }

@test "files a killed deploy swapped in are put back before the next deploy reads them" {
  seed_remote_app
  kit deploy --tag sha-aaa
  printf 'changed-password' | kit env set env/api.env SMTP_PASSWORD
  KILL_AT_PULL=1 run kit deploy --tag sha-bbb
  [ "$status" -ne 0 ]
  [[ $(live_api_env) == *"SMTP_PASSWORD=changed-password"* ]]
  run kit status
  [[ $output == *"interrupted: a deploy stopped before it finished"* ]]
  # This deploy fails too: it must put back sha-aaa's files, not the killed deploy's.
  FAIL_BUILD=sha-bbb run kit deploy --tag sha-bbb
  [[ $output == *"an earlier deploy stopped before it finished"* ]]
  [[ $(live_api_env) == *'SMTP_PASSWORD=sm$$tp#pass'* ]]
  [ "$(remote_state current)" = sha-aaa ]
  [[ $(last_history) == *"failed sha-bbb; restored sha-aaa"* ]]
  grep -q "recovered the files of an interrupted deploy" "$REMOTE_HOME/$APP_DIR_REL/.kit/state/history"
}

@test "a rollback after a killed deploy runs with the files of the release it left" {
  seed_remote_app
  kit deploy --tag sha-aaa
  printf 'bbb-password' | kit env set env/api.env SMTP_PASSWORD
  kit deploy --tag sha-bbb
  printf 'ccc-password' | kit env set env/api.env SMTP_PASSWORD
  KILL_AT_PULL=1 run kit deploy --tag sha-ccc
  [ "$status" -ne 0 ]
  run kit rollback
  [ "$status" -eq 0 ]
  [[ $output == *"an earlier deploy stopped before it finished"* ]]
  [[ $(live_api_env) == *"SMTP_PASSWORD=bbb-password"* ]]
  [ "$(running api)" = id-sha-aaa-api ]
  [ "$(remote_state current)" = sha-aaa ]
  [ "$(remote_state previous)" = sha-bbb ]
}

@test "a deploy that finishes leaves nothing to recover and no temporary label files" {
  kit deploy --tag sha-aaa
  kit deploy --tag sha-bbb
  run kit deploy --tag sha-ccc
  [[ $output != *"stopped before it finished"* ]]
  [ ! -e "$REMOTE_HOME/$APP_DIR_REL/.kit/backup" ]
  [ -z "$(find "$REMOTE_HOME/$APP_DIR_REL/.kit/state" -name '*.tmp')" ]
  [ "$(remote_state previous)" = sha-bbb ]
}
