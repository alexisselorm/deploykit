#!/usr/bin/env bats

load helpers

setup() {
  setup_project
}

@test "init on a new project detects its name and Traefik layout" {
  rm deploy/manifest.yml
  mv "$PROJECT" "$BATS_TEST_TMPDIR/My_Project"
  cd "$BATS_TEST_TMPDIR/My_Project"
  run kit init --server own --recipient "$RECIPIENT"
  [ "$status" -eq 0 ]
  [ "$(yq '.project' deploy/manifest.yml)" = my_project ]
  [ "$(yq '.traefik' deploy/manifest.yml)" = external ]
  [ "$(yq '.environments.prod.server' deploy/manifest.yml)" = own ]
}

@test "init detects a bundled Traefik" {
  rm deploy/manifest.yml
  yq -i '.services.traefik = {"image": "traefik:v3.6"} | del(.networks."traefik-public")' docker-compose.prod.yml
  kit init --server own --recipient "$RECIPIENT"
  [ "$(yq '.traefik' deploy/manifest.yml)" = bundled ]
}

@test "a new project needs a server kind and a recipient" {
  rm deploy/manifest.yml
  run kit init --recipient "$RECIPIENT"
  [ "$status" -eq 1 ]
  run kit init --server own
  [ "$status" -eq 1 ]
}

@test "init writes one sops rule per environment" {
  kit init --recipient "$RECIPIENT"
  kit init --env staging --server shared --recipient "$RECIPIENT"
  [ "$(yq '.creation_rules[0].path_regex' .sops.yaml)" = '^deploy/prod/.*\.sops$' ]
  [ "$(yq '.creation_rules[1].path_regex' .sops.yaml)" = '^deploy/staging/.*\.sops$' ]
  [ "$(yq '.environments.staging.server' deploy/manifest.yml)" = shared ]
}

@test "moving to an own server is recorded on the environment" {
  run kit init --server own --dir apps/sample-app
  [ "$status" -eq 0 ]
  [[ $output == *"now runs on a own server"* ]]
  [ "$(yq '.environments.prod.server' deploy/manifest.yml)" = own ]
}

@test "init un-ignores encrypted env files a broad .gitignore would hide" {
  printf '.env\n.env.*\n!.env.example\nenv/*.env\n' >.gitignore
  kit init --recipient "$RECIPIENT"
  run git check-ignore -q deploy/prod/.env.sops
  [ "$status" -ne 0 ]
  run git check-ignore -q .kit/render
  [ "$status" -eq 0 ]
}
