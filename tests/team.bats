#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_env
  age-keygen -o "$BATS_TEST_TMPDIR/bob.key" 2>/dev/null
  BOB=$(age-keygen -y "$BATS_TEST_TMPDIR/bob.key")
}

as_bob() { SOPS_AGE_KEY_FILE=$BATS_TEST_TMPDIR/bob.key "$@"; }
prod_keys() { yq '.creation_rules[0].age' .sops.yaml; }
# The encrypted value lines only, without sops' own metadata, which updatekeys also rewrites.
values_of() { grep -v '^sops_' "deploy/prod/env/$1.sops"; }

@test "add lets the new key decrypt every file of the environment" {
  kit team add bob "$BOB"
  [ "$(prod_keys)" = "$RECIPIENT,$BOB" ]
  [ "$(yq '.bob' deploy/team.yml)" = "$BOB" ]
  for f in .env env/api.env env/worker.env env/db.env; do
    as_bob sops decrypt --input-type dotenv --output-type dotenv "deploy/prod/$f.sops" >/dev/null
  done
}

@test "add to one environment leaves the others alone" {
  kit init --env staging --server shared --recipient "$RECIPIENT" 2>/dev/null
  kit env import "$FIXTURE" --env staging 2>/dev/null
  before=$(cat deploy/prod/env/api.env.sops)
  kit team add bob "$BOB" --env staging
  [ "$(prod_keys)" = "$RECIPIENT" ]
  [ "$(cat deploy/prod/env/api.env.sops)" = "$before" ]
  as_bob sops decrypt --input-type dotenv --output-type dotenv deploy/staging/env/api.env.sops >/dev/null
}

@test "add reuses a known key for a second environment" {
  kit init --env staging --server shared --recipient "$RECIPIENT" 2>/dev/null
  kit team add bob "$BOB"
  kit team add bob --env staging
  [ "$(yq '.creation_rules[1].age' .sops.yaml)" = "$RECIPIENT,$BOB" ]
}

@test "add refuses bad names, bad keys and a second key for a name" {
  run kit team add Bob "$BOB"
  [ "$status" -ne 0 ]
  run kit team add bob not-a-key
  [ "$status" -ne 0 ]
  run kit team add bob
  [[ $output == *"give their age public key"* ]]
  [ "$(prod_keys)" = "$RECIPIENT" ]
  [ ! -e deploy/team.yml ]
  kit team add bob "$BOB"
  run kit team add bob "$RECIPIENT"
  [[ $output == *"already has a different key"* ]]
  run kit team add carol "$BOB"
  [[ $output == *"already belongs to bob"* ]]
}

@test "adding someone twice re-syncs instead of duplicating the key" {
  kit team add bob "$BOB"
  kit team add bob "$BOB"
  [ "$(prod_keys)" = "$RECIPIENT,$BOB" ]
}

@test "add without a key that can decrypt fails and names the files" {
  run as_bob kit team add bob "$BOB"
  [ "$status" -ne 0 ]
  [[ $output == *"deploy/prod/env/api.env.sops"* ]]
}

@test "list names known keys and marks the rest unnamed" {
  kit team add bob "$BOB"
  run kit team list
  [ "$status" -eq 0 ]
  [[ $output == *prod* ]]
  [[ $output == *"(unnamed)"*"$RECIPIENT"* ]]
  [[ $output == *bob*"$BOB"* ]]
}

@test "remove takes the key off, rotates the data key and lists what to rotate" {
  kit team add bob "$BOB"
  before=$(values_of db.env)
  run kit team remove bob
  [ "$status" -eq 0 ]
  [[ $output == *"git history"* ]]
  [[ $output == *"env/db.env"*"POSTGRES_PASSWORD"* ]]
  [ "$(prod_keys)" = "$RECIPIENT" ]
  # Same plaintext under a new data key gives a new ciphertext; updatekeys alone keeps it.
  [ "$(values_of db.env)" != "$before" ]
  for f in .env env/api.env env/worker.env env/db.env; do
    run as_bob sops decrypt --input-type dotenv --output-type dotenv "deploy/prod/$f.sops"
    [ "$status" -ne 0 ]
  done
  [ "$(value_of env/db.env POSTGRES_PASSWORD)" = pw-123 ]
  [ "$(yq '.bob // "gone"' deploy/team.yml)" = gone ]
}

@test "remove refuses to leave an environment without recipients" {
  before=$(cat deploy/prod/env/api.env.sops)
  run kit team remove "$RECIPIENT"
  [ "$status" -ne 0 ]
  [[ $output == *"only recipient"* ]]
  [ "$(prod_keys)" = "$RECIPIENT" ]
  [ "$(cat deploy/prod/env/api.env.sops)" = "$before" ]
}

@test "remove from one environment keeps the name while another still has the key" {
  kit init --env staging --server shared --recipient "$RECIPIENT" 2>/dev/null
  kit team add bob "$BOB"
  kit team add bob --env staging
  kit team remove bob --env staging
  [ "$(yq '.bob' deploy/team.yml)" = "$BOB" ]
  [ "$(prod_keys)" = "$RECIPIENT,$BOB" ]
}

@test "removing ci needs --yes" {
  age-keygen -o "$BATS_TEST_TMPDIR/ci.key" 2>/dev/null
  kit team add ci "$(age-keygen -y "$BATS_TEST_TMPDIR/ci.key")"
  run kit team remove ci
  [[ $output == *"--yes"* ]]
  kit team remove ci --yes
  [ "$(prod_keys)" = "$RECIPIENT" ]
}

@test "remove of an unknown name fails" {
  run kit team remove nobody
  [ "$status" -ne 0 ]
  [[ $output == *"not in deploy/team.yml"* ]]
}

@test "an earlier .sops.yaml rule matching the environment stops add, remove and list" {
  kit team add bob "$BOB"
  # A catch-all rule first: sops would encrypt with it, ignoring the rule kit team edits.
  AGE=$BOB yq -i '.creation_rules = [{"path_regex": "^deploy/", "age": strenv(AGE)}] + .creation_rules' .sops.yaml
  before=$(cat .sops.yaml)
  run kit team remove bob
  [ "$status" -ne 0 ]
  [[ $output == *"creation_rules[0] also matches deploy/prod/"* ]]
  [ "$(cat .sops.yaml)" = "$before" ]
  run kit team add carol "$RECIPIENT"
  [ "$status" -ne 0 ]
  run kit team list
  [[ $output == *"creation_rules[0] also matches deploy/prod/"* ]]
  [[ $output != *"$BOB"* ]]
}

@test "a rule without path_regex matches every file, so it also shadows the environment" {
  yq -i '.creation_rules += [{"age": "age1unused"}] | .creation_rules = [.creation_rules[-1]] + .creation_rules[:-1]' .sops.yaml
  run kit team add bob "$BOB"
  [ "$status" -ne 0 ]
  [[ $output == *"creation_rules[0] also matches deploy/prod/"* ]]
}

@test "a rule for another path before the environment's rule is fine" {
  yq -i '.creation_rules = [{"path_regex": "^secrets/", "age": "age1unused"}] + .creation_rules' .sops.yaml
  kit team add bob "$BOB"
  [ "$(yq '.creation_rules[1].age' .sops.yaml)" = "$RECIPIENT,$BOB" ]
}
