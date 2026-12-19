# shellcheck shell=bash

if [[ -t 2 ]]; then
  C_RED=$'\e[31m' C_YELLOW=$'\e[33m' C_BLUE=$'\e[34m' C_GREEN=$'\e[32m' C_RESET=$'\e[0m'
else
  C_RED='' C_YELLOW='' C_BLUE='' C_GREEN='' C_RESET=''
fi

info() { printf '%s==>%s %s\n' "$C_BLUE" "$C_RESET" "$*" >&2; }
ok()   { printf '%sok:%s %s\n' "$C_GREEN" "$C_RESET" "$*" >&2; }
declare -g WARNINGS=()
warn() { WARNINGS+=("$*"); printf '%swarning:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()  { printf '%serror:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die()  { err "$*"; exit 1; }

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool not found in PATH (install the pinned tools with: $KIT_ROOT/scripts/install-deps.sh)"
  done
}

random_secret() {
  case $1 in
    hex32) od -An -tx1 -N32 /dev/urandom | tr -d ' \n' ;;
    hex64) od -An -tx1 -N64 /dev/urandom | tr -d ' \n' ;;
    base64-32) head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n' ;;
    *) die "unknown generate kind: $1" ;;
  esac
}
