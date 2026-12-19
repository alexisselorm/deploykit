#!/usr/bin/env bats

load helpers

setup() {
  setup_project
}

@test "kit tui execs kit-tui with the project and environment" {
  cat >"$BATS_TEST_TMPDIR/kit-tui" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$KIT_TUI_ARGS"
EOF
  chmod +x "$BATS_TEST_TMPDIR/kit-tui"
  run env KIT_TUI_BIN="$BATS_TEST_TMPDIR/kit-tui" KIT_TUI_ARGS="$BATS_TEST_TMPDIR/args" \
    kit tui --kit-bin /opt/kit
  [ "$status" -eq 0 ]
  mapfile -t got <"$BATS_TEST_TMPDIR/args"
  [ "${got[0]}" = "--project" ]
  [ "${got[1]}" = "$PROJECT" ]
  [ "${got[2]}" = "--env" ]
  [ "${got[3]}" = "prod" ]
  [ "${got[4]}" = "--kit-bin" ]
  [ "${got[5]}" = "/opt/kit" ]
}

@test "kit tui forwards the selected environment" {
  cat >"$BATS_TEST_TMPDIR/kit-tui" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$KIT_TUI_ARGS"
EOF
  chmod +x "$BATS_TEST_TMPDIR/kit-tui"
  run env KIT_TUI_BIN="$BATS_TEST_TMPDIR/kit-tui" KIT_TUI_ARGS="$BATS_TEST_TMPDIR/args" \
    kit tui --env staging
  [ "$status" -eq 0 ]
  mapfile -t got <"$BATS_TEST_TMPDIR/args"
  [ "${got[0]}" = "--project" ]
  [ "${got[2]}" = "--env" ]
  [ "${got[3]}" = "staging" ]
}

@test "kit tui explains when kit-tui is missing or not executable" {
  run env KIT_TUI_BIN=/nonexistent/kit-tui kit tui
  [ "$status" -ne 0 ]
  [[ $output == *"kit-tui is not executable"* ]]
}
