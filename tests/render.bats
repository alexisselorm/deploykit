#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_env
}

@test "rendered env files are exactly what the server had" {
  kit render
  for f in .env env/api.env env/worker.env env/db.env; do
    diff <(grep -v '^$' "$FIXTURE/$f") .kit/render/prod/$f
  done
}

@test "rendered files are private" {
  kit render
  [ "$(stat -c %a .kit/render/prod/env/api.env)" = 600 ]
  [ "$(stat -c %a .kit/render/prod/.kit/plan.env)" = 600 ]
}

@test "bundle carries compose file, remote script, plan and migrations" {
  kit render
  [ -f .kit/render/prod/docker-compose.prod.yml ]
  [ -x .kit/render/prod/.kit/remote.sh ]
  grep -qx 'KIT_SERVER=shared' .kit/render/prod/.kit/plan.env
  grep -qx 'KIT_TRAEFIK=external' .kit/render/prod/.kit/plan.env
  [ "$(cat .kit/render/prod/.kit/migrations)" = "$(printf 'api\tnode dist/migrate.js')" ]
}

@test "values listed together under match must be equal" {
  printf '"drifted"' | sops set --input-type dotenv --output-type dotenv --value-stdin \
    deploy/prod/env/worker.env.sops '["API_AUTH_TOKEN"]'
  run kit render
  [ "$status" -eq 1 ]
  [[ $output == *"env/worker.env:API_AUTH_TOKEN differs from env/api.env:INTERNAL_TOKEN"* ]]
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
  [ "$status" -ne 0 ]
}

@test "render refuses a non-empty --out directory" {
  mkdir out && touch out/x
  run kit render --out out
  [ "$status" -eq 1 ]
  [[ $output == *"must be empty"* ]]
}
