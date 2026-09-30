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

@test "set accepts an empty value only for optional secrets" {
  kit secrets init --recipient "$RECIPIENT"
  yq -i '.secrets.S3_BUCKET = {"optional": true}' deploy/manifest.yml
  printf '' | kit secrets set S3_BUCKET
  [ "$(secret_value S3_BUCKET)" = "" ]
  run bash -c "printf '' | '$KIT_REPO/bin/kit' secrets set SMTP_PASSWORD"
  [ "$status" -eq 1 ]
}

@test "import reads values the way compose does" {
  kit secrets init --recipient "$RECIPIENT"
  cat >server.env <<'ENV'
# from the server
SMTP_PASSWORD=admin:$$apr1$$H6us$$Ig/   # inline comment
FRONTEND_DOMAIN="example.com"
NODE_ENV=production
ENV
  run kit secrets import server.env
  [ "$status" -eq 0 ]
  [ "$(secret_value SMTP_PASSWORD)" = 'admin:$apr1$H6us$Ig/' ]
  [ "$(secret_value FRONTEND_DOMAIN)" = example.com ]
  [[ $output == *"not imported: NODE_ENV"* ]]
}

@test "import maps names with --rename and reports unchanged values" {
  kit secrets init --recipient "$RECIPIENT"
  echo 'POSTGRES_PASSWORD=pw-1' >db.env
  kit secrets import db.env --rename POSTGRES_PASSWORD=DB_PASSWORD
  [ "$(secret_value DB_PASSWORD)" = pw-1 ]
  run kit secrets import db.env --rename POSTGRES_PASSWORD=DB_PASSWORD
  [[ $output == *"DB_PASSWORD unchanged"* ]]
}

@test "import skips empty values for required secrets" {
  kit secrets init --recipient "$RECIPIENT"
  echo 'SMTP_PASSWORD=' >server.env
  run kit secrets import server.env
  [ "$status" -eq 0 ]
  [[ $output == *"SMTP_PASSWORD is empty"* ]]
  run secret_value SMTP_PASSWORD
  [ "$status" -ne 0 ]
}

@test "import refuses one key arriving with two different values" {
  kit secrets init --recipient "$RECIPIENT"
  printf 'POSTGRES_PASSWORD=a\nDB_PASSWORD=b\n' >mixed.env
  run kit secrets import mixed.env --rename POSTGRES_PASSWORD=DB_PASSWORD
  [ "$status" -eq 1 ]
  [[ $output == *"appears twice"* ]]
}

@test "import warns about a bare dollar compose was expanding" {
  kit secrets init --recipient "$RECIPIENT"
  echo 'SMTP_PASSWORD=abc$HOME' >server.env
  run kit secrets import server.env
  [[ $output == *"bare \$"* ]]
}
