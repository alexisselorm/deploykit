#!/usr/bin/env bats

load helpers

# The repository can commit symlinks; none of them may lead kit outside the project.
setup() {
  setup_project
  init_env
  setup_fake_server
  OUTSIDE=$BATS_TEST_TMPDIR/outside
  mkdir -p "$OUTSIDE"
  printf 'operator-only\n' >"$OUTSIDE/private.key"
}

@test "a files: entry that is a symlink is refused, not uploaded" {
  ln -s "$OUTSIDE/private.key" notes.txt
  yq -i '.files = ["notes.txt"]' deploy/manifest.yml
  run kit deploy --tag sha-aaa
  [ "$status" -eq 1 ]
  [[ $output == *"file path goes through a symlink: notes.txt"* ]]
  [ ! -e "$REMOTE_HOME/apps/sample-app/notes.txt" ]
}

@test "an encrypted env file that is a symlink is refused" {
  mv deploy/prod/env/db.env.sops "$OUTSIDE/other.env.sops"
  ln -s "$OUTSIDE/other.env.sops" deploy/prod/env/db.env.sops
  run kit deploy --tag sha-aaa
  [ "$status" -eq 1 ]
  [[ $output == *"goes through a symlink: deploy/prod/env/db.env.sops"* ]]
}

@test "a symlinked deploy directory is refused" {
  mv deploy/prod "$OUTSIDE/prod"
  ln -s "$OUTSIDE/prod" deploy/prod
  run kit check
  [ "$status" -eq 1 ]
  [[ $output == *"goes through a symlink"* ]]
}

@test "creating an env file never writes through a committed temp-file symlink" {
  yq -i '.env_files = ["env/new.env"]' deploy/manifest.yml
  ln -s "$OUTSIDE/private.key" deploy/prod/env/new.env.sops.tmp
  EDITOR=true kit env edit env/new.env
  [ "$(cat "$OUTSIDE/private.key")" = operator-only ]
  [ ! -L deploy/prod/env/new.env.sops ]
}

@test "render refuses a symlinked .kit/render instead of deleting its target" {
  mkdir -p "$OUTSIDE/prod" .kit
  touch "$OUTSIDE/prod/keep"
  ln -s "$OUTSIDE" .kit/render
  run kit render
  [ "$status" -eq 1 ]
  [[ $output == *"goes through a symlink"* ]]
  [ -e "$OUTSIDE/prod/keep" ]
  [ ! -e "$OUTSIDE/prod/.env" ]
}
