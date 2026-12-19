#!/usr/bin/env bash
# Runs on the server from <app dir>/.kit/. Needs only bash, docker compose and flock.
#
# A release is the exact set of images the stack ran, kept as local tags
# <KIT_IMAGE_NS>:<service>-current and -previous, so rollback works however images are tagged
# upstream and prune never deletes what a rollback needs. Restoring a release re-points each
# service's own image reference at the release's image instead of overriding the reference:
# compose only recreates a container whose image or config actually changes, and an override
# with a different image name would recreate every container, live sessions included.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# A dry run runs the uploaded copy of this script against the live app directory, so it can
# plan with the new bundle without replacing the server's installed kit files.
APP_DIR=${KIT_APP_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}
cd "$APP_DIR"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/plan.env"
MIGRATIONS=$SCRIPT_DIR/migrations
STATE=.kit/state
INCOMING=${KIT_INCOMING:-.kit/incoming}
BACKUP=.kit/backup
mkdir -p "$STATE"
read -r -a PROTECTED <<<"${KIT_PROTECTED:-}"
MIGRATION_FAILED=""

log() { printf '[%s] %s\n' "$KIT_APP" "$*" >&2; }
die() { log "error: $*"; exit 1; }
json_quote() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '"%s"' "$s"
}
json_list() {
  local first=1 item
  printf '['
  for item in "$@"; do
    ((first)) || printf ','
    first=0
    json_quote "$item"
  done
  printf ']'
}
record() {
  local by=""
  # Checked again here: the client is not trusted to have validated it.
  if [[ ${KIT_ACTOR:-} =~ ^[A-Za-z0-9._-]{1,64}$ && ${KIT_ACTOR_VIA:-} =~ ^(ci|ssh)$ ]]; then
    by=" by $KIT_ACTOR ($KIT_ACTOR_VIA)"
  fi
  printf '%s %s%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" "$by" >>"$STATE/history"
}
label_of() { cat "$STATE/$1" 2>/dev/null || true; }
# Through a temporary file and a rename, so a kill never leaves a label empty or half written.
write_label() { printf '%s\n' "$2" >"$STATE/.$1.tmp" && mv -f "$STATE/.$1.tmp" "$STATE/$1"; }

# No -p: compose names the project after this directory, exactly as a manual
# `docker compose` here would, so existing stacks and container_names keep matching.
compose() { docker compose -f "$KIT_COMPOSE_FILE" "$@"; }

release_tag() { printf '%s:%s-%s' "$KIT_IMAGE_NS" "$1" "$2"; }
has_image() { docker image inspect "$1" >/dev/null 2>&1; }
image_id() { docker image inspect --format '{{.Id}}' "$1" 2>/dev/null; }

is_protected() {
  local p
  for p in "${PROTECTED[@]}"; do [[ $p == "$1" ]] && return 0; done
  return 1
}

managed_services() {
  local service
  while IFS= read -r service; do
    is_protected "$service" || printf '%s\n' "$service"
  done < <(compose config --services)
}

running_image() {
  local container
  container=$(compose ps -q "$1" 2>/dev/null | head -n 1)
  [[ -n $container ]] || return 1
  docker inspect --format '{{.Image}}' "$container"
}

# `config --images <service>` also lists the service's dependencies, so read the one image
# from the JSON model instead. Compose indents it with Go's fixed two-space layout, which lets
# awk find it without jq on the server.
service_ref() {
  local config=${CONFIG_JSON:-}
  [[ -n $config ]] || config=$(compose config --format json)
  awk -v s="$1" '
    $0 == "  \"services\": {" { in_services = 1; next }
    in_services && ($0 == "  }," || $0 == "  }") { exit }
    in_services && $0 == "    \"" s "\": {" { in_service = 1; next }
    in_service && /^    }/ { exit }
    in_service && /^      "image": "/ { line = $0; sub(/^      "image": "/, "", line); sub(/",?$/, "", line); print line; exit }
  ' <<<"$config"
}

# Returns 0 when every running managed service already matches <slot>.
matches_release() {
  local slot=$1 service id
  while IFS= read -r service; do
    id=$(running_image "$service") || continue
    [[ $id == "$(image_id "$(release_tag "$service" "$slot")")" ]] || return 1
  done < <(managed_services)
}

have_release() {
  local slot=$1 service
  while IFS= read -r service; do
    has_image "$(release_tag "$service" "$slot")" && return 0
  done < <(managed_services)
  return 1
}

up_managed() {
  local services
  mapfile -t services < <(managed_services)
  if ((${#PROTECTED[@]})); then
    # Starts protected services only when they are missing; never recreates them.
    compose up -d --no-recreate "${PROTECTED[@]}"
    compose up -d --wait --wait-timeout "$KIT_WAIT_TIMEOUT" --remove-orphans --no-deps "$@" "${services[@]}"
  else
    compose up -d --wait --wait-timeout "$KIT_WAIT_TIMEOUT" --remove-orphans "$@"
  fi
}

restore_release() {
  local slot=$1 service tag ref target
  # Resolve references as the restored files name them, not as the failed deploy's --tag did,
  # so no tag is left naming an image it never held.
  unset IMAGE_TAG
  local CONFIG_JSON
  CONFIG_JSON=$(compose config --format json)
  while IFS= read -r service; do
    tag=$(release_tag "$service" "$slot")
    has_image "$tag" || continue
    ref=$(service_ref "$service")
    if [[ -z $ref || $ref == *@* ]]; then
      log "cannot restore $service: its image '$ref' is pinned by digest"
      continue
    fi
    target=$(image_id "$tag")
    [[ $(image_id "$ref") == "$target" ]] || docker tag "$target" "$ref"
  done < <(managed_services)
  up_managed --pull never
  touch "$STATE/restored"
}

# The labels are written after every tag has moved, previous first: an interruption leaves
# them naming the release the tags held before, never one they do not hold yet.
promote_running_to_current() {
  local label=$1 service id previous=""
  if have_release current && ! matches_release current; then
    previous=$(label_of current)
    while IFS= read -r service; do
      has_image "$(release_tag "$service" current)" \
        && docker tag "$(release_tag "$service" current)" "$(release_tag "$service" previous)"
    done < <(managed_services)
  fi
  while IFS= read -r service; do
    id=$(running_image "$service") || continue
    docker tag "$id" "$(release_tag "$service" current)"
  done < <(managed_services)
  [[ -z $previous ]] || write_label previous "$previous"
  write_label current "$label"
}

# New files arrive in .kit/incoming. They replace the live ones only for this deploy; the
# replaced files are kept so a failed migration or health check can put them back.
apply_incoming() {
  [[ -d $INCOMING ]] || die "nothing uploaded to deploy"
  rm -rf "$BACKUP"
  mkdir -p "$BACKUP"
  : >"$BACKUP/.new-files"
  local file
  while IFS= read -r -d '' file; do
    file=${file#./}
    if [[ -e $file ]]; then
      mkdir -p "$BACKUP/$(dirname "$file")"
      # Renamed into place, so a kill mid-copy never leaves a torn file for recovery to restore.
      cp -p "$file" "$BACKUP/.partial" && mv -f "$BACKUP/.partial" "$BACKUP/$file"
    else
      printf '%s\n' "$file" >>"$BACKUP/.new-files"
    fi
    mkdir -p "$(dirname "$file")"
    cp -p "$INCOMING/$file" "$file"
  done < <(cd "$INCOMING" && find . -type f -print0)
  rm -rf "$INCOMING"
}

restore_files() {
  [[ -d $BACKUP ]] || return 0
  local file
  while IFS= read -r -d '' file; do
    file=${file#./}
    [[ $file == .new-files || $file == .partial ]] && continue
    cp -p "$BACKUP/$file" "$file"
  done < <(cd "$BACKUP" && find . -type f -print0)
  while IFS= read -r file; do
    [[ -n $file ]] && rm -f "$file"
  done < <(cat "$BACKUP/.new-files" 2>/dev/null)
  rm -rf "$BACKUP"
  log "restored the previous compose and env files"
}

# A backup that outlived its deploy means that deploy was killed (a dropped SSH connection, a
# cancelled CI job) after it began swapping files in and before it finished. The live files
# are then partly the new upload while the containers still run the old release, so the
# backup is put back before anything else reads them.
recover_interrupted() {
  [[ -d $BACKUP ]] || return 0
  log "an earlier deploy stopped before it finished; putting back the files it replaced"
  restore_files
  record "recovered the files of an interrupted deploy"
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

# On a live stack the dependencies are already up, and letting `run` start them would
# recreate any whose config changed in this deploy.
run_migrations() {
  local service command no_deps=() done_with
  # Skipped when the same commands already succeeded with the same images. Recorded only on
  # success, so a failed migration runs again on the next deploy even though its image was
  # pulled. An image whose id can't be read always migrates.
  done_with=$(migrations_fingerprint) || done_with=""
  if [[ -n $done_with && $done_with == "$(cat "$STATE/migrated" 2>/dev/null)" ]]; then
    log "migrations skipped: same images and commands as the last successful run"
    return
  fi
  rm -f "$STATE/migrated"
  [[ -z $(compose ps -q 2>/dev/null) ]] || no_deps=(--no-deps)
  while IFS=$'\t' read -r service command; do
    [[ -n $service ]] || continue
    log "migrating: $service: $command"
    if ! compose run --rm -T "${no_deps[@]}" "$service" sh -c "$command" </dev/null; then
      MIGRATION_FAILED=$service
      return 1
    fi
  done <"$MIGRATIONS"
  [[ -z $done_with ]] || printf '%s\n' "$done_with" >"$STATE/migrated"
}

# One line per migration: service, the image id its reference now names, and the command.
migrations_fingerprint() {
  local service command id CONFIG_JSON
  [[ -s $MIGRATIONS ]] || return 1
  CONFIG_JSON=$(compose config --format json)
  while IFS=$'\t' read -r service command; do
    [[ -n $service ]] || continue
    id=$(image_id "$(service_ref "$service")") && [[ -n $id ]] || return 1
    printf '%s\t%s\t%s\n' "$service" "$id" "$command"
  done <"$MIGRATIONS"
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

  apply_incoming
  rm -f "$STATE/restored"
  local services
  mapfile -t services < <(managed_services)
  if ! compose pull "${services[@]}"; then
    restore_files
    die "pulling images failed; nothing was changed"
  fi
  if ! run_migrations; then
    restore_files
    record "failed $label; migration in $MIGRATION_FAILED"
    die "migration failed in $MIGRATION_FAILED; files restored, running containers untouched"
  fi

  if up_managed; then
    # The new files now run, so they are no longer something to put back.
    rm -rf "$BACKUP"
    promote_running_to_current "$label"
    record "deployed $label"
    compose ps
    log "deployed $label"
    # In the background, off the deploy's clock. Releases are tagged, so nothing a rollback
    # needs is dangling. fd 9 is closed so the prune doesn't hold the deploy lock.
    nohup docker image prune -f </dev/null >/dev/null 2>&1 9>&- &
    return
  fi

  compose ps || true
  compose logs --tail=50 || true
  restore_files
  if have_release current; then
    log "health check failed; restoring $(label_of current)"
    restore_release current || { record "failed $label; restoring $(label_of current) also failed"; die "rollback also failed"; }
    record "failed $label; restored $(label_of current)"
    die "deploy of $label failed; restored $(label_of current) and its files"
  fi
  record "failed $label; nothing to roll back to"
  die "deploy of $label failed and there is no earlier release to roll back to"
}

rollback() {
  have_release previous || die "no previous release recorded"
  local from to
  from=$(label_of current) to=$(label_of previous)
  log "rolling back from $from to $to"
  restore_release previous || die "rollback to $to failed"

  local service swap
  while IFS= read -r service; do
    swap=$(release_tag "$service" swap)
    has_image "$(release_tag "$service" current)" && docker tag "$(release_tag "$service" current)" "$swap"
    has_image "$(release_tag "$service" previous)" && docker tag "$(release_tag "$service" previous)" "$(release_tag "$service" current)"
    if has_image "$swap"; then
      docker tag "$swap" "$(release_tag "$service" previous)"
      docker rmi "$swap" >/dev/null
    fi
  done < <(managed_services)
  write_label previous "$from"
  write_label current "$to"
  record "rolled back to $to"
  compose ps
  log "running $to; the next deploy pulls fresh images again"
}

project_name() {
  if [[ -f $KIT_COMPOSE_FILE ]]; then
    compose config 2>/dev/null | sed -n 's/^name: //p' | head -n 1
  else
    basename "$APP_DIR" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]//g; s/^[^a-z0-9]*//'
  fi
}

# What a deploy of the uploaded files would do, without doing it.
PLAN_NAME="" PLAN_RECREATE=() PLAN_CREATE=() PLAN_UNCHANGED=() PLAN_OTHER=()
plan_prepare() {
  local tag=$1 name action line
  [[ -d $INCOMING ]] || die "nothing uploaded to plan"
  [[ -z $tag ]] || export IMAGE_TAG=$tag
  name=$(project_name)
  PLAN_NAME=$name
  local planned=(docker compose -p "$name" --project-directory "$INCOMING" -f "$INCOMING/$KIT_COMPOSE_FILE")
  local services=() output
  mapfile -t services < <("${planned[@]}" config --services | while IFS= read -r s; do is_protected "$s" || echo "$s"; done)
  if ((${#PROTECTED[@]})); then
    output=$("${planned[@]}" --dry-run up -d --remove-orphans --no-deps "${services[@]}" 2>&1) || true
  else
    output=$("${planned[@]}" --dry-run up -d --remove-orphans 2>&1) || true
  fi
  rm -rf "$INCOMING"
  PLAN_RECREATE=() PLAN_CREATE=() PLAN_UNCHANGED=() PLAN_OTHER=()
  while IFS= read -r line; do
    [[ $line =~ Container[[:space:]]+([^[:space:]]+)[[:space:]]+(Recreate|Create|Running|Start|Remove)[[:space:]]*$ ]] || continue
    action=${BASH_REMATCH[2]}
    case $action in
      Recreate) PLAN_RECREATE+=("${BASH_REMATCH[1]}") ;;
      Create) PLAN_CREATE+=("${BASH_REMATCH[1]}") ;;
      Running) PLAN_UNCHANGED+=("${BASH_REMATCH[1]}") ;;
      *) PLAN_OTHER+=("${BASH_REMATCH[1]} ($action)") ;;
    esac
  done <<<"$output"
}

plan() {
  plan_prepare "$1"
  echo "project:     $PLAN_NAME in $APP_DIR"
  echo "recreate:    ${PLAN_RECREATE[*]:-none}"
  echo "create:      ${PLAN_CREATE[*]:-none}"
  echo "unchanged:   ${PLAN_UNCHANGED[*]:-none}"
  ((${#PLAN_OTHER[@]} == 0)) || echo "other:       ${PLAN_OTHER[*]}"
  ((${#PROTECTED[@]} == 0)) || echo "protected:   ${PROTECTED[*]} (never pulled or recreated)"
  echo "note: images are compared as they are on the server now; a deploy pulls first"
}

plan_json() {
  plan_prepare "$1"
  printf '{"schema_version":1,"project":%s,"app_dir":%s,"recreate":%s,"create":%s,"unchanged":%s,"other":%s,"protected":%s,"note":%s}\n' \
    "$(json_quote "$PLAN_NAME")" \
    "$(json_quote "$APP_DIR")" \
    "$(json_list ${PLAN_RECREATE[@]+"${PLAN_RECREATE[@]}"})" \
    "$(json_list ${PLAN_CREATE[@]+"${PLAN_CREATE[@]}"})" \
    "$(json_list ${PLAN_UNCHANGED[@]+"${PLAN_UNCHANGED[@]}"})" \
    "$(json_list ${PLAN_OTHER[@]+"${PLAN_OTHER[@]}"})" \
    "$(json_list ${PROTECTED[@]+"${PROTECTED[@]}"})" \
    "$(json_quote "images are compared as they are on the server now; a deploy pulls first")"
}

# A reference names a registry only when its first path component looks like a host
# (a dot, a port, or localhost); "postgres:15-alpine" is Docker Hub with a tag, not a host.
registry_of() {
  local ref=$1 first
  [[ $ref == */* ]] || return 1
  first=${ref%%/*}
  [[ $first == *.* || $first == *:* || $first == localhost ]] || return 1
  printf '%s' "$first"
}

check_registry_access() {
  local ref service registry checked=0
  declare -A seen=()
  local CONFIG_JSON
  CONFIG_JSON=$(compose config --format json 2>/dev/null) || return 0
  while IFS= read -r service; do
    ref=$(service_ref "$service")
    registry=$(registry_of "$ref") || continue
    [[ -v seen[$registry] ]] && continue
    seen[$registry]=1
    checked=1
    if docker manifest inspect "$ref" >/dev/null 2>&1; then
      echo "registry:  can read $ref"
    else
      echo "registry:  cannot read $ref (no valid login for $registry on this server; CI deploys log in each run, from a laptop set KIT_REGISTRY_TOKEN and KIT_REGISTRY_USER)"
    fi
  done < <(managed_services)
  ((checked)) || echo "registry:  no managed service pulls from a registry host; nothing to check"
}

status() {
  echo "app:       $KIT_APP ($KIT_ENV, $KIT_SERVER server, traefik $KIT_TRAEFIK) in $APP_DIR"
  echo "current:   $(label_of current)"
  echo "previous:  $(label_of previous)"
  [[ ! -f $STATE/restored ]] || echo "restored:  yes (images point at a recorded release; the next deploy pulls again)"
  [[ ! -d $BACKUP ]] || echo "interrupted: a deploy stopped before it finished; the next deploy or rollback puts its replaced files back"
  ((${#PROTECTED[@]} == 0)) || echo "protected: ${PROTECTED[*]}"
  check_registry_access || true
  echo
  compose ps
  echo
  tail -n 5 "$STATE/history" 2>/dev/null || true
}

status_json() {
  local service ref id line first=1
  printf '{"schema_version":1,"app":%s,"environment":%s,"server":%s,"traefik":%s,"dir":%s,"current":%s,"previous":%s,"restored":%s,"interrupted":%s,"protected":%s,"services":[' \
    "$(json_quote "$KIT_APP")" \
    "$(json_quote "$KIT_ENV")" \
    "$(json_quote "$KIT_SERVER")" \
    "$(json_quote "$KIT_TRAEFIK")" \
    "$(json_quote "$APP_DIR")" \
    "$(json_quote "$(label_of current)")" \
    "$(json_quote "$(label_of previous)")" \
    "$(if [[ -f $STATE/restored ]]; then echo true; else echo false; fi)" \
    "$(if [[ -d $BACKUP ]]; then echo true; else echo false; fi)" \
    "$(json_list ${PROTECTED[@]+"${PROTECTED[@]}"})"
  while IFS= read -r service; do
    [[ -n $service ]] || continue
    ref=$(service_ref "$service" || true)
    id=$(running_image "$service" || true)
    ((first)) || printf ','
    first=0
    printf '{"name":%s,"image":%s,"running_id":%s}' \
      "$(json_quote "$service")" "$(json_quote "$ref")" "$(json_quote "$id")"
  done < <(managed_services)
  printf '],"registry":['
  first=1
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    ((first)) || printf ','
    first=0
    json_quote "$line"
  done < <(check_registry_access || true)
  printf '],"history":['
  first=1
  if [[ -f $STATE/history ]]; then
    while IFS= read -r line; do
      [[ -n $line ]] || continue
      ((first)) || printf ','
      first=0
      json_quote "$line"
    done < <(tail -n 5 "$STATE/history")
  fi
  printf ']}\n'
}

action=${1:-}
shift || true
tag=""
if [[ $action == deploy || $action == plan ]] && [[ -n ${1:-} && $1 != --* ]]; then
  tag=$1
  shift
  [[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || die "invalid tag: '$tag'"
fi
json_mode=0
if [[ ${1:-} == --json ]]; then
  case $action in
    status | plan) json_mode=1; shift ;;
    *) die "--json is only supported by status and plan" ;;
  esac
fi
# dry-run plan with a registry token puts --login after --json
if [[ ${1:-} == --login ]]; then
  [[ $# -eq 3 ]] || die "usage: --login REGISTRY USER (token on stdin)"
  login_registry=$2 login_user=$3
  set --
fi
(($# == 0)) || die "unexpected arguments: $*"

case $action in
  deploy | rollback | plan)
    lock
    if [[ $action == deploy && -n ${KIT_UPLOAD_ID:-} && $(cat .kit/upload-id 2>/dev/null) != "$KIT_UPLOAD_ID" ]]; then
      die "another upload replaced this deploy's files before it started; nothing was changed, deploy again"
    fi
    [[ $action == plan ]] || recover_interrupted
    preflight
    if [[ -n ${login_registry:-} ]]; then registry_login "$login_registry" "$login_user"; fi
    case $action in
      deploy) deploy "$tag" ;;
      rollback) rollback ;;
      plan) if ((json_mode)); then plan_json "$tag"; else plan "$tag"; fi ;;
    esac
    ;;
  status) if ((json_mode)); then status_json; else status; fi ;;
  *) die "usage: remote.sh deploy [TAG] | plan [TAG] [--json] | rollback | status [--json] [--login REGISTRY USER]" ;;
esac
