#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_env
}

@test "a project whose env files match their examples passes" {
  run kit check
  [ "$status" -eq 0 ]
  [[ $output == *"consistent"* ]]
}

@test "check needs no decryption key" {
  unset SOPS_AGE_KEY_FILE
  run kit check
  [ "$status" -eq 0 ]
}

@test "a variable added to an example but not to prod fails" {
  echo 'NEW_SHARED_SECRET=change-me' >>env/api.env.example
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"NEW_SHARED_SECRET is in env/api.env.example but not in prod's env/api.env"* ]]
}

@test "allow_missing accepts a documented variable prod leaves unset" {
  echo 'OPTIONAL_URL=' >>env/api.env.example
  yq -i '.allow_missing = ["env/api.env:OPTIONAL_URL"]' deploy/manifest.yml
  run kit check
  [ "$status" -eq 0 ]
}

@test "a prod variable missing from the example only warns" {
  sed -i '/^PORT=/d' env/api.env.example
  run kit check
  [ "$status" -eq 0 ]
  [[ $output == *"sets PORT, which env/api.env.example does not document"* ]]
}

@test "an env file the stack reads but prod lacks fails with a hint" {
  rm deploy/prod/env/worker.env.sops
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"deploy/prod/env/worker.env.sops is missing"*"kit env pull"* ]]
}

@test "every env_file form in compose is discovered" {
  yq -i '.services.web.env_file = [{"path": "./env/web.env", "required": false}]' docker-compose.prod.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"deploy/prod/env/web.env.sops is missing"* ]]
}

@test "traefik external rejects a compose file that runs Traefik" {
  yq -i '.services.traefik = {"image": "traefik:v3.6"}' docker-compose.prod.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"set traefik: bundled"* ]]
}

@test "traefik bundled needs a Traefik service and an own server" {
  yq -i '.traefik = "bundled"' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"bundled cannot run on a shared server"* ]]
  yq -i '.environments.prod.server = "own"' deploy/manifest.yml
  run kit check
  [[ $output == *"has no Traefik service"* ]]
}

@test "match entries must exist in their files" {
  yq -i '.match += [["env/api.env:NOPE", "env/worker.env:API_URL"]]' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"prod's env/api.env has no NOPE"* ]]
}

@test "a plaintext env file tracked by git fails" {
  cp "$FIXTURE/env/db.env" env/db.env
  git add -f env/db.env
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"env/db.env is tracked by git in plaintext"* ]]
}

@test "project names may contain underscores" {
  yq -i '.project = "forex_trading_bot_connector"' deploy/manifest.yml
  run kit check
  [ "$status" -eq 0 ]
}

@test "an unknown environment says how to add it" {
  run kit check --env staging
  [ "$status" -eq 1 ]
  [[ $output == *"no environments.staging"*"kit init --env staging"* ]]
}

@test "a project that is not set up yet says how to set it up" {
  rm deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"not set up for deploykit yet"*"kit init"* ]]
}

@test "an older manifest version is refused" {
  yq -i '.version = 1' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"version '1' is not supported"* ]]
}

@test "a migration service with a fixed IP is refused, naming a usable sibling" {
  yq -i '.services.api.networks = {"internal": {"ipv4_address": "172.28.0.10"}} | .services.api_worker = {"image": .services.api.image, "networks": ["internal"]}' docker-compose.prod.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"migrate service 'api' has a fixed IP address"*"use a service with the same image: api_worker"* ]]
}

@test "protected services must exist and cannot run migrations" {
  yq -i '.protected = ["nope", "api"]' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"protected service 'nope' is not defined"* ]]
  [[ $output == *"migrate service 'api' is protected"* ]]
}

@test "check reports the kit version CI runs" {
  run kit check
  [[ $output == *"this machine runs deploykit"*"CI runs v2"* ]]
}

@test "check warns when CI pins a different kit version" {
  sed -i 's/deploy.yml@v2/deploy.yml@v1/; s/kit-ref: v2/kit-ref: v1/' .github/workflows/deploy.yml
  run kit check
  [[ $output == *"CI runs deploykit v1 but this machine runs"* ]]
}

@test "unknown manifest keys are refused instead of ignored" {
  yq -i '.protect = ["web"] | .environments.prod.hostname = "x"' deploy/manifest.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"uses protect,environments.prod.hostname, which deploykit"*"does not know"* ]]
}

@test "protected services with CI pinned to a kit that ignores them fail the check" {
  yq -i '.protected = ["web"]' deploy/manifest.yml
  sed -i 's/deploy.yml@v2/deploy.yml@v2.0.0/; s/kit-ref: v2/kit-ref: v2.0.0/' .github/workflows/deploy.yml
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"CI's deploykit v2.0.0 ignores"* ]]
}

@test "the fixed-IP suggestion never names a protected service" {
  yq -i '.services.api.networks = {"internal": {"ipv4_address": "172.28.0.10"}} | .services.api_worker = {"image": .services.api.image, "networks": ["internal"]} | .services.api_mailer = {"image": .services.api.image}' docker-compose.prod.yml
  yq -i '.protected = ["api_worker"]' deploy/manifest.yml
  run kit check
  [[ $output == *"use a service with the same image: api_mailer)"* ]]
  [[ $output != *"same image: api_worker"* ]]
}

@test "the fixed-IP message says when no usable sibling exists" {
  yq -i '.services.api.networks = {"internal": {"ipv4_address": "172.28.0.10"}} | .services.api_worker = {"image": .services.api.image}' docker-compose.prod.yml
  yq -i '.protected = ["api_worker"]' deploy/manifest.yml
  run kit check
  [[ $output == *"every other service with its image is protected or has a fixed address too"* ]]
}
