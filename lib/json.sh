# shellcheck shell=bash

# Helpers for --json output. Stdout carries only the JSON document; info/warn/err stay on
# stderr through common.sh so callers can capture stdout without stripping log lines.
SCHEMA_VERSION=1

need_json() { need jq; }

json_array() {
  if (($#)); then
    printf '%s\n' "$@" | jq -R . | jq -s -c .
  else
    printf '[]'
  fi
}

json_line_array() {
  local line
  local -a lines=()
  while IFS= read -r line; do lines+=("$line"); done
  json_array "${lines[@]}"
}

json_parse() {
  jq "$@"
}
