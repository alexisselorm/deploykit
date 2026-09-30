#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_secrets
}

@test "complete example project passes check" {
  run kit check
  [ "$status" -eq 0 ]
  [[ $output == *"consistent"* ]]
}

@test "check needs no decryption key" {
  unset SOPS_AGE_KEY_FILE
  run kit check
  [ "$status" -eq 0 ]
}

@test "placeholder not declared in manifest fails" {
  echo 'EXTRA=${NOT_DECLARED}' >>env/worker.env.tmpl
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *'env/worker.env.tmpl: ${NOT_DECLARED} is not declared'* ]]
}

@test "declared required secret without a value fails with a hint" {
  yq -i '.secrets.STRIPE_KEY = {"required": true}' deploy/manifest.yml
  echo 'STRIPE_KEY=${STRIPE_KEY}' >>env/api.env.tmpl
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"STRIPE_KEY is missing (run: kit secrets set STRIPE_KEY --env prod)"* ]]
}

@test "missing generated secret points at fill" {
  yq -i '.secrets.NEW_TOKEN = {"generate": "hex32"}' deploy/manifest.yml
  echo 'NEW=${NEW_TOKEN}' >>env/api.env.tmpl
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"NEW_TOKEN is missing (run: kit secrets fill --env prod, then commit)"* ]]
}

@test "shell-style default expressions are rejected" {
  echo 'MODE=${MODE:-fast}' >>env/api.env.tmpl
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *'unsupported expression ${MODE:-fast}'* ]]
}

@test "quoted placeholders are rejected" {
  echo "QUOTED='\${SMTP_PASSWORD}'" >>env/api.env.tmpl
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"must not be inside quotes"* ]]
}

@test "unknown generate kind is rejected" {
  yq -i '.secrets.SERVICE_TOKEN = {"generate": "hex7"}' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"unknown generate kind 'hex7'"* ]]
}

@test "shared mode rejects a compose file that runs its own traefik" {
  yq -i '.services.traefik = {"image": "traefik:v3.6"}' docker-compose.prod.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"must not run its own Traefik"* ]]
}

@test "solo mode rejects the external traefik-public network" {
  yq -i '.mode = "solo"' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"mode solo"*"traefik-public"* ]]
}

@test "migration service must exist in compose" {
  yq -i '.migrate[0].service = "backend"' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"migrate service 'backend' is not defined"* ]]
}

@test "template paths cannot escape the project" {
  yq -i '.templates += ["../outside.env.tmpl"]' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"template path not allowed"* ]]
}

@test "a rendered env file tracked by git fails" {
  echo x >env/api.env
  git add -f env/api.env
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"env/api.env is tracked by git"* ]]
}

@test "unsupported manifest version stops immediately" {
  yq -i '.version = 2' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"unsupported version '2'"* ]]
}

@test "a project that is not set up yet says how to set it up" {
  rm deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"not set up for deploykit yet"*"/dockerize"* ]]
}

@test "project names may contain underscores" {
  yq -i '.project = "forex_trading_bot_connector"' deploy/manifest.yml
  run kit check
  [ "$status" -eq 0 ]
}

@test "optional secrets may be absent" {
  yq -i '.secrets.S3_BUCKET = {"optional": true}' deploy/manifest.yml
  echo 'S3_BUCKET=${S3_BUCKET}' >>env/api.env.tmpl
  run kit check
  [ "$status" -eq 0 ]
}

@test "a secret needs exactly one kind" {
  yq -i '.secrets.SMTP_PASSWORD = {"required": true, "optional": true}' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"exactly one of"* ]]
}
