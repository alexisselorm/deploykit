#!/usr/bin/env bats

load helpers

setup() {
  setup_project
}

@test "the library reports the version without yq on PATH" {
  run env PATH=/usr/bin:/bin /bin/bash -c 'source "$1/deploykit.sh"; kit version' _ "$KIT_REPO"
  [ "$status" -eq 0 ]
  [ "$output" = "deploykit $(cat "$KIT_REPO/VERSION")" ]
}

@test "the library exposes the deploykit alias and kit_* wrappers" {
  run bash -c 'source "$1/deploykit.sh"; deploykit version; type -t kit_deploy kit_check kit_env_list' _ "$KIT_REPO"
  [ "$status" -eq 0 ]
  [[ $output == *"deploykit $(cat "$KIT_REPO/VERSION")"* ]]
  [[ $output == *"function"* ]]
}

@test "the library keeps its helpers out of the caller's shell" {
  run bash -c 'source "$1/deploykit.sh"; printf "%s|%s|%s|%s\n" "$(type -t err 2>/dev/null || true)" "$(type -t cmd_deploy 2>/dev/null || true)" "$(type -t die 2>/dev/null || true)" "$(type -t kit_deploy 2>/dev/null || true)"' _ "$KIT_REPO"
  [ "$status" -eq 0 ]
  [ "$output" = "|||function" ]
}

@test "a failing library call returns non-zero and does not exit the caller" {
  empty=$BATS_TEST_TMPDIR/empty
  mkdir -p "$empty"
  run bash -c 'source "$1/deploykit.sh"; kit_check -C "$2" >/dev/null 2>&1; s=$?; echo "status=$s"; echo alive' _ "$KIT_REPO" "$empty"
  [ "$status" -eq 0 ]
  [[ $output == *"status=1"* ]]
  [[ $output == *"alive"* ]]
}

@test "library wrappers forward -C and --env to commands" {
  init_env
  run bash -c 'source "$1/deploykit.sh"; kit_check -C "$2" --env prod' _ "$KIT_REPO" "$PROJECT"
  [ "$status" -eq 0 ]
  [[ $output == *"consistent"* ]]

  run bash -c 'source "$1/deploykit.sh"; kit_env_list -C "$2" --env prod' _ "$KIT_REPO" "$PROJECT"
  [ "$status" -eq 0 ]
  [[ $output == *"env/api.env"* ]]
}

@test "bin/kit still accepts -C before and after the command" {
  init_env
  run "$KIT_REPO/bin/kit" -C "$PROJECT" env list
  [ "$status" -eq 0 ]
  [[ $output == *"env/api.env"* ]]
  run "$KIT_REPO/bin/kit" env list -C "$PROJECT"
  [ "$status" -eq 0 ]
  [[ $output == *"env/api.env"* ]]
}
