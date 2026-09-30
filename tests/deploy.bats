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

@test "migrations on a live stack never start or recreate dependencies" {
  kit deploy --tag sha-aaa
  : >"$DOCKER_LOG"
  kit deploy --tag sha-bbb
  grep -q ' run --rm -T --no-deps api ' "$DOCKER_LOG"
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
  [[ $output == *"target: deploy@203.0.113.10:22 apps/sample-app (host from manifest, user from manifest, port from default)"* ]]
}

@test "the manifest's host wins over VPS_HOST, with a warning" {
  kit deploy --tag sha-aaa
  VPS_HOST=other.invalid run kit status
  [[ $output == *"VPS_HOST is set but environments.prod.host"*"(203.0.113.10) is used"* ]]
  [[ $output == *"target: deploy@203.0.113.10"* ]]
}

@test "VPS_HOST fills in when the manifest has no host" {
  yq -i 'del(.environments.prod.host)' deploy/manifest.yml
  kit deploy --tag sha-aaa
  VPS_HOST=ci.invalid run kit status
  [[ $output == *"target: deploy@ci.invalid:22"*"host from VPS_HOST"* ]]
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
