#!/usr/bin/env bats

load helpers

# A service that prod never runs, whose env file compose may skip.
add_optional_service() {
  yq -i '.services.extra = {"image": "busybox", "profiles": ["extra"], "env_file": [{"path": "./env/extra.env", "required": false}]}' docker-compose.prod.yml
  printf 'EXTRA_KEY=\nTOKEN=\n' >env/extra.env.example
}

setup() {
  setup_project
  init_env
  add_optional_service
}

@test "check skips an optional env file the environment does not set" {
  run kit check
  [ "$status" -eq 0 ]
  [[ $output == *"env/extra.env is optional and not set for prod"* ]]
}

@test "a file required by any service stays required" {
  yq -i '.services.worker.env_file += ["./env/extra.env"]' docker-compose.prod.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"deploy/prod/env/extra.env.sops is missing"* ]]
}

@test "string and path-only references are required" {
  yq -i '.services.extra.env_file = [{"path": "./env/extra.env"}]' docker-compose.prod.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"deploy/prod/env/extra.env.sops is missing"* ]]
}

@test "render leaves out an unset optional file and decrypts a set one" {
  kit render 2>/dev/null
  [ ! -e .kit/render/prod/env/extra.env ]
  [ -f .kit/render/prod/env/api.env ]
  printf 'x1' | kit env set env/extra.env EXTRA_KEY 2>/dev/null
  printf 'x2' | kit env set env/extra.env TOKEN 2>/dev/null
  kit render 2>/dev/null
  grep -qx 'EXTRA_KEY=x1' .kit/render/prod/env/extra.env
}

@test "deploy succeeds without the optional file" {
  setup_fake_server
  run kit deploy --tag sha-aaa
  [ "$status" -eq 0 ]
  [ ! -e "$REMOTE_HOME/apps/sample-app/env/extra.env" ]
}

@test "set creates an unset optional file" {
  printf 'v' | kit env set env/extra.env EXTRA_KEY 2>/dev/null
  [ -f deploy/prod/env/extra.env.sops ]
  [ "$(value_of env/extra.env EXTRA_KEY)" = v ]
}

@test "list and unset accept an unset optional file" {
  run kit env list
  [[ $output == *"(optional, not set for prod)"* ]]
  run kit env unset env/extra.env EXTRA_KEY
  [ "$status" -eq 0 ]
  [ ! -e deploy/prod/env/extra.env.sops ]
}

@test "match ignores an unset optional file and enforces it once set" {
  yq -i '.match += [["env/api.env:INTERNAL_TOKEN", "env/extra.env:TOKEN"]]' deploy/manifest.yml
  run kit check
  [ "$status" -eq 0 ]
  kit render 2>/dev/null
  printf 'v' | kit env set env/api.env INTERNAL_TOKEN 2>/dev/null
  [ ! -e deploy/prod/env/extra.env.sops ]
  printf 'v' | kit env set env/extra.env EXTRA_KEY 2>/dev/null
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"match: prod's env/extra.env has no TOKEN"* ]]
  sops set --input-type dotenv --output-type dotenv deploy/prod/env/extra.env.sops '["TOKEN"]' '"w"'
  run kit render
  [ "$status" -ne 0 ]
  [[ $output == *"env/extra.env:TOKEN differs from env/api.env:INTERNAL_TOKEN"* ]]
}

@test "diff does not count an optional file absent on both sides" {
  setup_fake_server
  seed_remote_app
  run kit env diff
  [ "$status" -eq 0 ]
}
