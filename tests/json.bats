#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_env
}

@test "info --json describes the project, services and resolved environments" {
  run --separate-stderr kit info --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '
    .schema_version == 1
    and .project == "sample-app"
    and .compose == "docker-compose.prod.yml"
    and .environment == "prod"
    and (.services | index("api"))
    and (.env_files | index("env/api.env"))
    and .environments[0].name == "prod"
    and .environments[0].sources.host == "manifest"
    and .environments[0].port == 22
  ' >/dev/null
}

@test "info lists every environment and resolves VPS_* fallbacks" {
  yq -i 'del(.environments.prod.host) | .environments.staging = {"server": "shared"}' deploy/manifest.yml
  run --separate-stderr env VPS_HOST=ci.invalid kit info --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '
    (.environments | map(.name) | sort) == ["prod", "staging"]
    and (.environments[] | select(.name == "prod") | .host == "ci.invalid")
    and (.environments[] | select(.name == "prod") | .sources.host == "VPS_HOST")
    and (.environments[] | select(.name == "staging") | .dir == "apps/sample-app-staging")
  ' >/dev/null
}

@test "check --json reports ok, errors and warnings separately" {
  run --separate-stderr kit check --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.schema_version == 1 and .ok == true and (.errors | length) == 0' >/dev/null

  printf 'NEW_KEY=x\n' >>.env.example
  printf 'UNDOCUMENTED=1\n' | kit env set .env UNDOCUMENTED
  run --separate-stderr kit check --json
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '
    .ok == false
    and (.errors | map(select(contains("NEW_KEY"))) | length) == 1
    and (.warnings | map(select(contains("UNDOCUMENTED"))) | length) == 1
  ' >/dev/null
  [[ $stderr == *"NEW_KEY is in .env.example but not in prod's .env"* ]]
}

@test "env list --json carries key states and never values" {
  run --separate-stderr kit env list --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '
    .environment == "prod"
    and (.files | map(.path)) == [".env", "env/api.env", "env/worker.env", "env/db.env"]
    and (.files[] | select(.path == "env/api.env") | .keys[] | select(.name == "INTERNAL_TOKEN") | .state) == "set"
  ' >/dev/null
  [[ $output != *"token-abc"* && $output != *"pw-123"* ]]
}

@test "env diff --json names differing keys without values" {
  setup_fake_server
  seed_remote_app
  run --separate-stderr kit env diff --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.has_differences == false and (.files | length) == 4' >/dev/null

  echo 'ONLY_REMOTE=secret-value' >>"$REMOTE_HOME/apps/sample-app/env/api.env"
  sed -i 's/pw-123/server-pw/' "$REMOTE_HOME/apps/sample-app/env/db.env"
  run --separate-stderr kit env diff --json
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '
    .has_differences == true
    and (.files[] | select(.path == "env/api.env") | .differences[] | select(.key == "ONLY_REMOTE" and .kind == "only_on_server"))
    and (.files[] | select(.path == "env/db.env") | .differences[] | select(.key == "POSTGRES_PASSWORD" and .kind == "differs"))
  ' >/dev/null
  [[ $output != *"secret-value"* && $output != *"server-pw"* ]]
}

@test "team list --json lists environments and named recipients" {
  run --separate-stderr kit team list --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e --arg key "$RECIPIENT" '
    .schema_version == 1
    and .environments[0].name == "prod"
    and .environments[0].recipients[0].key == $key
    and .environments[0].recipients[0].name == null
  ' >/dev/null
}

@test "status --json reports release, services, registry and history" {
  setup_fake_server
  kit deploy --tag sha-aaa
  run --separate-stderr kit status --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '
    .schema_version == 1
    and .app == "sample-app"
    and .environment == "prod"
    and .current == "sha-aaa"
    and .services[0].name == "api"
    and (.services | map(.name) | index("web"))
    and (.registry | length) > 0
    and (.history | map(select(contains("deployed sha-aaa"))) | length) == 1
  ' >/dev/null
}

@test "status --json falls back when the installed remote script is older" {
  setup_fake_server
  kit deploy --tag sha-aaa
  cat >"$REMOTE_HOME/apps/sample-app/.kit/remote.sh" <<'EOF'
#!/usr/bin/env bash
if [[ ${2:-} == --json ]]; then echo 'error: unexpected arguments: --json' >&2; exit 1; fi
echo "app: old remote"
echo "current: sha-aaa"
EOF
  run --separate-stderr kit status --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.schema_version == 1 and .fallback == "text" and (.text | contains("old remote"))' >/dev/null
}

@test "deploy --dry-run --json reports recreate and unchanged containers" {
  setup_fake_server
  FAKE_BUILD=b1 kit deploy
  forget_recreations
  echo id-b2-api >"$FAKE_DOCKER/images/ghcr.io_example_sample-app_api_latest"
  run --separate-stderr env FAKE_BUILD=b1 bash -c '"$1" deploy --dry-run --json' _ "$KIT_REPO/bin/kit"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '
    .schema_version == 1
    and .project == "sample-app"
    and (.recreate | index("sample-app-api"))
    and (.unchanged | index("sample-app-web"))
  ' >/dev/null
  [ -z "$(recreated)" ]
  [ "$(running api)" = id-b1-api ]
}

@test "deploy --json is refused without --dry-run" {
  run kit deploy --json
  [ "$status" -ne 0 ]
  [[ $output == *"--json is only supported with --dry-run"* ]]
}
