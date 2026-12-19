# shellcheck shell=bash

cmd_tui() {
  local bin=""
  if [[ -n ${KIT_TUI_BIN:-} ]]; then
    bin=$KIT_TUI_BIN
  elif command -v kit-tui >/dev/null 2>&1; then
    bin=$(command -v kit-tui)
  elif [[ -x $KIT_ROOT/bin/kit-tui ]]; then
    bin=$KIT_ROOT/bin/kit-tui
  else
    die "kit-tui is not installed (install with: install.sh --with-tui, or: uv tool install --from \"$KIT_ROOT/tui\")"
  fi
  [[ -x $bin ]] || die "kit-tui is not executable: $bin"
  exec "$bin" --project "$PROJECT_DIR" --env "$KIT_ENV" "$@"
}
