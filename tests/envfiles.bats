#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_env
}

@test "import stores every env file the stack reads, encrypted" {
  for f in .env env/api.env env/worker.env env/db.env; do
    [ -f "deploy/prod/$f.sops" ]
    run grep -q 'token-abc\|pw-123\|sample.example.com' "deploy/prod/$f.sops"
    [ "$status" -ne 0 ]
  done
  [ "$(value_of env/api.env SMTP_PASSWORD)" = 'sm$$tp#pass' ]
}

@test "set escapes values for compose and updates every matched key" {
  printf 'new$token' | kit env set env/api.env INTERNAL_TOKEN
  [ "$(value_of env/api.env INTERNAL_TOKEN)" = 'new$$token' ]
  [ "$(value_of env/worker.env API_AUTH_TOKEN)" = 'new$$token' ]
}

@test "set --generate creates a random value" {
  kit env set env/api.env INTERNAL_TOKEN --generate hex32
  [[ $(value_of env/api.env INTERNAL_TOKEN) =~ ^[0-9a-f]{64}$ ]]
}

@test "set adds a variable the file did not have" {
  printf 'value-1' | kit env set env/api.env NEW_KEY
  [ "$(value_of env/api.env NEW_KEY)" = value-1 ]
}

@test "set keeps the value out of every jq argument list" {
  mkdir -p "$BATS_TEST_TMPDIR/argv-bin"
  real_jq=$(command -v jq)
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>%q\nexec %q "$@"\n' \
    "$BATS_TEST_TMPDIR/jq-argv" "$real_jq" >"$BATS_TEST_TMPDIR/argv-bin/jq"
  chmod +x "$BATS_TEST_TMPDIR/argv-bin/jq"
  printf 'secret-marker-1' | PATH=$BATS_TEST_TMPDIR/argv-bin:$PATH kit env set env/api.env INTERNAL_TOKEN
  [ "$(value_of env/api.env INTERNAL_TOKEN)" = secret-marker-1 ]
  [ -s "$BATS_TEST_TMPDIR/jq-argv" ]
  ! grep -q secret-marker-1 "$BATS_TEST_TMPDIR/jq-argv"
}

@test "set refuses values compose would alter" {
  run bash -c "printf 'a #b' | '$KIT_REPO/bin/kit' env set env/api.env SMTP_PASSWORD"
  [ "$status" -eq 1 ]
  [[ $output == *"whitespace followed by #"* ]]
}

@test "set refuses files the stack does not read" {
  run bash -c "printf x | '$KIT_REPO/bin/kit' env set env/other.env KEY"
  [ "$status" -eq 1 ]
  [[ $output == *"not an env file this stack reads"* ]]
}

@test "edit seeds a missing file from its example" {
  rm deploy/prod/env/db.env.sops
  EDITOR=true kit env edit env/db.env
  [ "$(value_of env/db.env POSTGRES_PASSWORD)" = change-me ]
}

@test "list compares keys with the example without decrypting" {
  echo 'NEW_KEY=x' >>env/api.env.example
  unset SOPS_AGE_KEY_FILE
  run kit env list
  [ "$status" -eq 0 ]
  [[ $output =~ NEW_KEY[[:space:]]+MISSING ]]
  [[ $output =~ SMTP_PASSWORD[[:space:]]+set ]]
}

@test "pull encrypts the server's files without writing plaintext locally" {
  setup_fake_server
  rm -r deploy/prod
  seed_remote_app
  run kit env pull
  [ "$status" -eq 0 ]
  [ "$(value_of env/db.env POSTGRES_PASSWORD)" = pw-123 ]
  run grep -rq 'pw-123' deploy .kit 2>/dev/null
  [ "$status" -ne 0 ]
}

@test "pull keeps existing files unless forced" {
  setup_fake_server
  seed_remote_app
  sed -i 's/pw-123/server-pw/' "$REMOTE_HOME/apps/sample-app/env/db.env"
  kit env pull
  [ "$(value_of env/db.env POSTGRES_PASSWORD)" = pw-123 ]
  kit env pull --force
  [ "$(value_of env/db.env POSTGRES_PASSWORD)" = server-pw ]
}

@test "diff names differing keys and never prints values" {
  setup_fake_server
  seed_remote_app
  run kit env diff
  [ "$status" -eq 0 ]
  echo 'ONLY_REMOTE=secret-value' >>"$REMOTE_HOME/apps/sample-app/env/api.env"
  sed -i 's/pw-123/server-pw/' "$REMOTE_HOME/apps/sample-app/env/db.env"
  run kit env diff
  [ "$status" -eq 1 ]
  [[ $output == *"env/api.env: ONLY_REMOTE only on the server"* ]]
  [[ $output == *"env/db.env: POSTGRES_PASSWORD differs"* ]]
  [[ $output != *"secret-value"* && $output != *"server-pw"* ]]
}

@test "unset removes a key and nothing else" {
  before=$(decrypted env/api.env | grep -v '^SMTP_PASSWORD=')
  kit env unset env/api.env SMTP_PASSWORD
  run value_of env/api.env SMTP_PASSWORD
  [ -z "$output" ]
  [ "$(decrypted env/api.env)" = "$before" ]
}

@test "unset removes every key listed with it under match" {
  run kit env unset env/api.env INTERNAL_TOKEN
  [[ $output == *"listed under match"* ]]
  run value_of env/worker.env API_AUTH_TOKEN
  [ -z "$output" ]
}
