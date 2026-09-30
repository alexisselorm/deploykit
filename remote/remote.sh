#!/usr/bin/env bash
# Runs on the server from <app dir>/.kit/. Needs only bash, docker compose and flock.
#
# A release is the exact set of images the stack ran, kept as local tags
# <KIT_IMAGE_NS>:<service>-current and -previous. That makes rollback independent of how
# images are tagged upstream (per-service builds, :latest, pinned tags all work), and the
# tags stop `docker image prune` from deleting what a rollback needs.
set -euo pipefail

APP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$APP_DIR"
# shellcheck source=/dev/null
source .kit/plan.env
STATE=.kit/state
PIN_FILE=.kit/pinned.yml
mkdir -p "$STATE"

log() { printf '[%s] %s\n' "$KIT_APP" "$*" >&2; }
die() { log "error: $*"; exit 1; }
record() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$STATE/history"; }
label_of() { cat "$STATE/$1" 2>/dev/null || true; }

# No -p: compose names the project after this directory, exactly as a manual
# `docker compose` here would, so existing stacks and container_names keep matching.
compose() {
  local files=(-f "$KIT_COMPOSE_FILE")
  if [[ ${KIT_USE_PIN:-} == 1 ]]; then files+=(-f "$PIN_FILE"); fi
  docker compose "${files[@]}" "$@"
}

release_tag() { printf '%s:%s-%s' "$KIT_IMAGE_NS" "$1" "$2"; }
has_image() { docker image inspect "$1" >/dev/null 2>&1; }

running_image() {
  local container
  container=$(compose ps -q "$1" 2>/dev/null | head -n 1)
  [[ -n $container ]] || return 1
  docker inspect --format '{{.Image}}' "$container"
}

services() { compose config --services; }

# Returns 0 when every running service already matches <slot>.
matches_release() {
  local slot=$1 service id
  while IFS= read -r service; do
    id=$(running_image "$service") || continue
    has_image "$(release_tag "$service" "$slot")" || return 1
    [[ $id == "$(docker image inspect --format '{{.Id}}' "$(release_tag "$service" "$slot")")" ]] || return 1
  done < <(services)
}

have_release() {
  local slot=$1 service found=1
  while IFS= read -r service; do
    has_image "$(release_tag "$service" "$slot")" && found=0
  done < <(services)
  return $found
}

write_pin() {
  local slot=$1 service ref
  {
    echo "services:"
    while IFS= read -r service; do
      ref=$(release_tag "$service" "$slot")
      has_image "$ref" || continue
      printf '  %s:\n    image: %s\n' "$service" "$ref"
    done < <(services)
  } >"$PIN_FILE"
}

start_pinned() {
  write_pin "$1"
  KIT_USE_PIN=1 compose up -d --wait --wait-timeout "$KIT_WAIT_TIMEOUT" --remove-orphans --pull never
}

promote_running_to_current() {
  local label=$1 service id
  if have_release current && ! matches_release current; then
    while IFS= read -r service; do
      has_image "$(release_tag "$service" current)" \
        && docker tag "$(release_tag "$service" current)" "$(release_tag "$service" previous)"
    done < <(services)
    label_of current >"$STATE/previous"
  fi
  while IFS= read -r service; do
    id=$(running_image "$service") || continue
    docker tag "$id" "$(release_tag "$service" current)"
  done < <(services)
  echo "$label" >"$STATE/current"
}

REGISTRY=""
registry_login() {
  REGISTRY=$1
  docker login "$REGISTRY" -u "$2" --password-stdin >/dev/null || die "docker login to $REGISTRY failed"
  trap 'docker logout "$REGISTRY" >/dev/null 2>&1 || true' EXIT
}

preflight() {
  docker compose version >/dev/null 2>&1 || die "docker compose is not available"
  if [[ $KIT_TRAEFIK == external ]] && ! docker network inspect traefik-public >/dev/null 2>&1; then
    if [[ $KIT_SERVER == own ]]; then
      die "the traefik-public network does not exist on this server; install Traefik first: kit server traefik --email <you> --env $KIT_ENV"
    fi
    die "the traefik-public network does not exist on this shared server; its Traefik is missing (ask the VPS admin)"
  fi
}

lock() {
  exec 9>.kit/lock
  flock -n 9 || die "another deploy or rollback of $KIT_APP is running"
}

run_migrations() {
  local service command
  while IFS=$'\t' read -r service command; do
    [[ -n $service ]] || continue
    log "migrating: $service: $command"
    compose run --rm -T "$service" sh -c "$command" </dev/null \
      || die "migration failed in $service; the running release was not touched"
  done <.kit/migrations
}

deploy() {
  local tag=$1 label
  if [[ -n $tag ]]; then
    export IMAGE_TAG=$tag
    label=$tag
  else
    label="images of $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  fi
  log "deploying ${tag:-the images named in $KIT_COMPOSE_FILE} (running: $(label_of current))"

  # First kit deploy of a stack that already runs: remember it, so there is something to
  # roll back to before this deploy is ever confirmed healthy.
  if ! have_release current && [[ -n $(compose ps -q 2>/dev/null) ]]; then
    promote_running_to_current "release running before deploykit"
  fi

  rm -f "$PIN_FILE"
  compose pull
  run_migrations

  if compose up -d --wait --wait-timeout "$KIT_WAIT_TIMEOUT" --remove-orphans; then
    promote_running_to_current "$label"
    record "deployed $label"
    docker image prune -f >/dev/null || true
    compose ps
    log "deployed $label"
    return
  fi

  compose ps || true
  compose logs --tail=50 || true
  if have_release current; then
    log "health check failed; restoring $(label_of current)"
    start_pinned current || { record "failed $label; restoring $(label_of current) also failed"; die "rollback also failed"; }
    record "failed $label; restored $(label_of current)"
    die "deploy of $label failed; restored $(label_of current)"
  fi
  record "failed $label; nothing to roll back to"
  die "deploy of $label failed and there is no earlier release to roll back to"
}

rollback() {
  have_release previous || die "no previous release recorded"
  local from to
  from=$(label_of current) to=$(label_of previous)
  log "rolling back from $from to $to"
  start_pinned previous || die "rollback to $to failed"

  local service swap
  while IFS= read -r service; do
    swap=$(release_tag "$service" swap)
    has_image "$(release_tag "$service" current)" && docker tag "$(release_tag "$service" current)" "$swap"
    has_image "$(release_tag "$service" previous)" && docker tag "$(release_tag "$service" previous)" "$(release_tag "$service" current)"
    if has_image "$swap"; then
      docker tag "$swap" "$(release_tag "$service" previous)"
      docker rmi "$swap" >/dev/null
    fi
  done < <(services)
  echo "$to" >"$STATE/current"
  echo "$from" >"$STATE/previous"
  record "rolled back to $to"
  compose ps
  log "pinned to $to; the next deploy unpins"
}

status() {
  echo "app:      $KIT_APP ($KIT_ENV, $KIT_SERVER server, traefik $KIT_TRAEFIK) in $APP_DIR"
  echo "current:  $(label_of current)"
  echo "previous: $(label_of previous)"
  [[ ! -f $PIN_FILE ]] || echo "pinned:   yes (rolled back; the next deploy unpins)"
  echo
  KIT_USE_PIN=$([[ -f $PIN_FILE ]] && echo 1) compose ps
  echo
  tail -n 5 "$STATE/history" 2>/dev/null || true
}

action=${1:-}
shift || true
tag=""
if [[ $action == deploy && -n ${1:-} && $1 != --* ]]; then
  tag=$1
  shift
  [[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || die "invalid tag: '$tag'"
fi
if [[ ${1:-} == --login ]]; then
  [[ $# -eq 3 ]] || die "usage: --login REGISTRY USER (token on stdin)"
  login_registry=$2 login_user=$3
  set --
fi
(($# == 0)) || die "unexpected arguments: $*"

case $action in
  deploy | rollback)
    lock
    preflight
    if [[ -n ${login_registry:-} ]]; then registry_login "$login_registry" "$login_user"; fi
    if [[ $action == deploy ]]; then deploy "$tag"; else rollback; fi
    ;;
  status) status ;;
  *) die "usage: remote.sh deploy [TAG] | rollback | status [--login REGISTRY USER]" ;;
esac
