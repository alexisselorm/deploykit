#!/usr/bin/env bats

load helpers

setup() {
  setup_project
}

@test "init writes a per-environment sops rule and an empty secrets file" {
  run kit secrets init --env staging --recipient "$RECIPIENT"
  [ "$status" -eq 0 ]
  [ -f deploy/secrets.staging.sops.yaml ]
  [ "$(yq '.creation_rules[0].path_regex' .sops.yaml)" = '^deploy/secrets\.staging\.sops\.yaml$' ]
  [ "$(yq '.creation_rules[0].age' .sops.yaml)" = "$RECIPIENT" ]
}

@test "init rejects something that is not an age public key" {
  run kit secrets init --recipient not-a-key
  [ "$status" -eq 1 ]
}

@test "fill generates only what is missing and keeps existing values" {
  kit secrets init --recipient "$RECIPIENT"
  kit secrets fill
  first=$(secret_value SERVICE_TOKEN)
  [[ $first =~ ^[0-9a-f]{64}$ ]]
  [[ $(secret_value DB_PASSWORD) =~ ^[A-Za-z0-9_-]{43}$ ]]

  run kit secrets fill
  [[ $output == *"no generated secrets were missing"* ]]
  [ "$(secret_value SERVICE_TOKEN)" = "$first" ]
}

@test "fill never invents values for required secrets" {
  kit secrets init --recipient "$RECIPIENT"
  kit secrets fill
  run secret_value SMTP_PASSWORD
  [ "$status" -ne 0 ]
}

@test "set reads the value from stdin" {
  kit secrets init --recipient "$RECIPIENT"
  printf 'a&b/c\\d$e' | kit secrets set SMTP_PASSWORD
  [ "$(secret_value SMTP_PASSWORD)" = 'a&b/c\d$e' ]
}

@test "set refuses keys the manifest does not declare" {
  kit secrets init --recipient "$RECIPIENT"
  run bash -c "printf x | '$KIT_REPO/bin/kit' secrets set UNDECLARED"
  [ "$status" -eq 1 ]
  [[ $output == *"not declared"* ]]
}

@test "set refuses values compose cannot parse literally" {
  kit secrets init --recipient "$RECIPIENT"
  run bash -c "printf 'abc #def' | '$KIT_REPO/bin/kit' secrets set SMTP_PASSWORD"
  [ "$status" -eq 1 ]
  [[ $output == *"whitespace followed by #"* ]]
  run bash -c "printf \"'quoted\" | '$KIT_REPO/bin/kit' secrets set SMTP_PASSWORD"
  [ "$status" -eq 1 ]
  [[ $output == *"starts with a quote"* ]]
}

@test "list shows missing keys without decrypting" {
  kit secrets init --recipient "$RECIPIENT"
  kit secrets fill
  unset SOPS_AGE_KEY_FILE
  run kit secrets list
  [ "$status" -eq 0 ]
  [[ $output == *"SERVICE_TOKEN"*"stored"* ]]
  [[ $output =~ SMTP_PASSWORD[[:space:]]+required[[:space:]]+MISSING ]]
}
