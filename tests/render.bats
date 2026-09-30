#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_secrets
}

@test "one secret feeds every template that references it" {
  kit render
  token=$(secret_value SERVICE_TOKEN)
  grep -qx "INTERNAL_TOKEN=$token" .kit/render/prod/env/api.env
  grep -qx "API_AUTH_TOKEN=$token" .kit/render/prod/env/worker.env
}

@test "builtins are substituted" {
  kit render
  grep -qx "PROJECT_NAME=sample-app" .kit/render/prod/.env
}

@test "non-prod environments get their own app name" {
  init_secrets staging
  kit render --env staging
  grep -qx "PROJECT_NAME=sample-app-staging" .kit/render/staging/.env
  grep -qx "KIT_APP=sample-app-staging" .kit/render/staging/.kit/plan.env
}

@test "dollar signs are escaped for compose and values are never expanded twice" {
  printf 'p&w/\\x$HOME${SERVICE_TOKEN}' | kit secrets set SMTP_PASSWORD
  kit render
  grep -qxF 'SMTP_PASSWORD=p&w/\x$$HOME$${SERVICE_TOKEN}' .kit/render/prod/env/api.env
}

@test "rendered files are private" {
  kit render
  [ "$(stat -c %a .kit/render/prod/env/api.env)" = 600 ]
  [ "$(stat -c %a .kit/render/prod/.kit/plan.env)" = 600 ]
}

@test "bundle carries compose file, remote script and migrations" {
  kit render
  [ -f .kit/render/prod/docker-compose.prod.yml ]
  [ -x .kit/render/prod/.kit/remote.sh ]
  [ "$(cat .kit/render/prod/.kit/migrations)" = "$(printf 'api\tnode dist/migrate.js')" ]
}

@test "extra files are shipped verbatim" {
  mkdir -p traefik
  echo 'entryPoints: {}' >traefik/traefik.yml
  yq -i '.files = ["traefik/traefik.yml"]' deploy/manifest.yml
  kit render
  cmp traefik/traefik.yml .kit/render/prod/traefik/traefik.yml
}

@test "render without the decryption key fails clearly" {
  unset SOPS_AGE_KEY_FILE
  run kit render
  [ "$status" -eq 1 ]
  [[ $output == *"could not decrypt"* ]]
}

@test "render refuses a non-empty --out directory" {
  mkdir out && touch out/x
  run kit render --out out
  [ "$status" -eq 1 ]
  [[ $output == *"must be empty"* ]]
}

@test "optional secrets render empty when unset" {
  yq -i '.secrets.S3_BUCKET = {"optional": true}' deploy/manifest.yml
  echo 'S3_BUCKET=${S3_BUCKET}' >>env/api.env.tmpl
  kit render
  grep -qx 'S3_BUCKET=' .kit/render/prod/env/api.env
}
