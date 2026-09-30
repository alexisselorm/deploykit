#!/usr/bin/env bash
# Runs on the server from ~/apps/<app>/.kit/. Needs only bash, docker compose and flock.
set -euo pipefail

APP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$APP_DIR"
# shellcheck source=/dev/null
source .kit/plan.env
STATE=.kit/state
mkdir -p "$STATE"

log() { printf '[%s] %s\n' "$KIT_APP" "$*" >&2; }
die() { log "error: $*"; exit 1; }
record() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$STATE/history"; }
compose() { docker compose -p "$KIT_APP" -f "$KIT_COMPOSE_FILE" "$@"; }
current_tag() { cat "$STATE/current" 2>/dev/null || true; }
previous_tag() { cat "$STATE/previous" 2>/dev/null || true; }

REGISTRY=""
registry_login() {
  REGISTRY=$1
  docker login "$REGISTRY" -u "$2" --password-stdin >/dev/null || die "docker login to $REGISTRY failed"
  trap 'docker logout "$REGISTRY" >/dev/null 2>&1 || true' EXIT
}

preflight() {
  docker compose version >/dev/null 2>&1 || die "docker compose is not available"
  if [[ $KIT_MODE == shared ]]; then
    docker network inspect traefik-public >/dev/null 2>&1 \
      || die "mode shared: the traefik-public network does not exist on this server"
  fi
}

lock() {
  exec 9>.kit/lock
  flock -n 9 || die "another deploy or rollback of $KIT_APP is running"
}

start() {
  IMAGE_TAG=$1 compose up -d --wait --wait-timeout "$KIT_WAIT_TIMEOUT" --remove-orphans
}

run_migrations() {
  local service command
  while IFS=$'\t' read -r service command; do
    [[ -n $service ]] || continue
    log "migrating: $service: $command"
    IMAGE_TAG=$1 compose run --rm -T "$service" sh -c "$command" </dev/null \
      || die "migration failed in $service; the running release was not touched"
  done <.kit/migrations
}

deploy() {
  local tag=$1 current
  current=$(current_tag)
  log "deploying $tag (running: ${current:-nothing})"

  IMAGE_TAG=$tag compose pull
  run_migrations "$tag"

  if start "$tag"; then
    if [[ -n $current && $current != "$tag" ]]; then echo "$current" >"$STATE/previous"; fi
    echo "$tag" >"$STATE/current"
    record "deployed $tag"
    docker image prune -f >/dev/null || true
    compose ps
    log "deployed $tag"
    return
  fi

  compose ps || true
  compose logs --tail=50 || true
  if [[ -n $current && $current != "$tag" ]]; then
    log "health check failed; rolling back to $current"
    start "$current" || { record "failed $tag; rollback to $current also failed"; die "rollback to $current also failed"; }
    record "failed $tag; rolled back to $current"
    die "deploy of $tag failed; rolled back to $current"
  fi
  record "failed $tag; nothing to roll back to"
  die "deploy of $tag failed and there is no earlier release to roll back to"
}

rollback() {
  local current previous
  current=$(current_tag)
  previous=$(previous_tag)
  [[ -n $previous ]] || die "no previous release recorded"
  log "rolling back from ${current:-nothing} to $previous"
  start "$previous" || die "rollback to $previous failed"
  echo "$previous" >"$STATE/current"
  if [[ -n $current ]]; then echo "$current" >"$STATE/previous"; fi
  record "rolled back to $previous"
  compose ps
}

status() {
  echo "app:      $KIT_APP ($KIT_ENV, $KIT_MODE)"
  echo "current:  $(current_tag)"
  echo "previous: $(previous_tag)"
  echo
  compose ps
  echo
  tail -n 5 "$STATE/history" 2>/dev/null || true
}

action=${1:-}
shift || true
tag=""
if [[ $action == deploy ]]; then
  tag=${1:-}
  shift || true
  [[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || die "invalid tag: '$tag'"
fi
if [[ ${1:-} == --login ]]; then
  [[ $# -eq 3 ]] || die "usage: --login REGISTRY USER (token on stdin)"
  login_registry=$2 login_user=$3
  set --
fi

case $action in
  deploy | rollback)
    lock
    preflight
    if [[ -n ${login_registry:-} ]]; then registry_login "$login_registry" "$login_user"; fi
    "$action" ${tag:+"$tag"}
    ;;
  status) status ;;
  *) die "usage: remote.sh deploy TAG | rollback | status [--login REGISTRY USER]" ;;
esac
