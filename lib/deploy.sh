# shellcheck shell=bash

cmd_render() {
  local out=""
  while (($#)); do
    case $1 in
      --out) [[ -n ${2:-} ]] || die "--out needs a directory"; out=$2; shift 2 ;;
      *) die "unknown option for render: $1" ;;
    esac
  done
  run_check || die "fix the problems above before rendering"
  if [[ -z $out ]]; then
    out=$PROJECT_DIR/.kit/render/$KIT_ENV
    ! has_symlink ".kit/render/$KIT_ENV" || die ".kit/render/$KIT_ENV goes through a symlink; remove it and render again"
    rm -rf -- "$out"
  elif [[ -e $out && -n $(ls -A -- "$out") ]]; then
    die "--out directory must be empty or absent: $out"
  fi
  render_stage "$out"
  ok "rendered $KIT_ENV into $out"
}

require_target() {
  [[ -n $TARGET_HOST ]] || die "no server for $KIT_ENV: set environments.$KIT_ENV.host in $MANIFEST_REL (or VPS_HOST)"
  [[ -n $TARGET_USER ]] || die "no SSH user for $KIT_ENV: set environments.$KIT_ENV.user in $MANIFEST_REL (or VPS_USER)"
  # ssh and ssh-keyscan would read a leading '-' as an option, e.g. -oProxyCommand=...
  [[ $TARGET_HOST =~ ^[A-Za-z0-9][A-Za-z0-9._:-]*$ ]] || die "invalid SSH host: '$TARGET_HOST'"
  [[ $TARGET_USER =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || die "invalid SSH user: '$TARGET_USER'"
  [[ $TARGET_PORT =~ ^[0-9]+$ ]] || die "invalid SSH port: $TARGET_PORT"
  need ssh
  # CI masks secret values in logs, so name where each part came from as well.
  info "target: $TARGET_USER@$TARGET_HOST:$TARGET_PORT $REMOTE_DIR (host from ${TARGET_SOURCE[host]}, user from ${TARGET_SOURCE[user]}, port from ${TARGET_SOURCE[port]})"
}

ssh_target() {
  # shellcheck disable=SC2086 # KIT_SSH_OPTS is a list of options by design
  ssh -p "$TARGET_PORT" -o BatchMode=yes ${KIT_SSH_OPTS:-} -- "$TARGET_USER@$TARGET_HOST" "$@"
}

# The registry token travels over the SSH session's stdin so it never appears in argv on either side.
remote_run() {
  local action=$1; shift
  local remote_cmd
  remote_cmd="${KIT_REMOTE_PREFIX:-}bash $(printf '%q' "${KIT_REMOTE_SCRIPT:-$REMOTE_DIR/.kit/remote.sh}") $action $*"
  if [[ -n ${KIT_REGISTRY_TOKEN:-} ]]; then
    [[ ${KIT_REGISTRY_USER:-} =~ ^[A-Za-z0-9._-]+$ ]] || die "KIT_REGISTRY_USER must be set with KIT_REGISTRY_TOKEN"
    local registry=${KIT_REGISTRY:-ghcr.io}
    [[ $registry =~ ^[A-Za-z0-9.:-]+$ ]] || die "invalid KIT_REGISTRY: $registry"
    printf '%s' "$KIT_REGISTRY_TOKEN" | ssh_target "$remote_cmd --login $registry $KIT_REGISTRY_USER"
  else
    ssh_target "$remote_cmd" </dev/null
  fi
}

# Who ran it, for the server's history. Outside CI this is only what the local machine claims.
actor_prefix() {
  local actor via
  if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    actor=${GITHUB_TRIGGERING_ACTOR:-${GITHUB_ACTOR:-}} via=ci
  else
    actor=$(git -C "$PROJECT_DIR" config user.email 2>/dev/null || true)
    actor=${actor%%@*}
    [[ -n $actor ]] || actor=$(whoami 2>/dev/null || true)
    via=ssh
  fi
  # The value lands unquoted on the remote command line, so only plain characters pass.
  [[ $actor =~ ^[A-Za-z0-9._-]{1,64}$ ]] || actor=unknown
  printf 'KIT_ACTOR=%s KIT_ACTOR_VIA=%s ' "$actor" "$via"
}

# Files land in .kit/incoming; the server swaps them in only as part of a deploy.
upload_bundle() {
  local stage=$1 dir kit
  dir=$(printf '%q' "$REMOTE_DIR")
  kit=$dir/.kit
  info "uploading to $TARGET_USER@$TARGET_HOST:$REMOTE_DIR"
  # Under the deploy lock, so an upload cannot swap the files a running deploy is reading.
  tar -C "$stage" -czf - . | ssh_target "umask 077 && mkdir -p $kit && exec 9>$kit/lock \
    && { flock -n 9 || { echo 'error: another deploy or rollback is running' >&2; exit 1; }; } \
    && rm -rf $kit/incoming && mkdir $kit/incoming \
    && tar -xzf - -C $kit/incoming \
    && mv -f $kit/incoming/.kit/remote.sh $kit/incoming/.kit/plan.env $kit/incoming/.kit/migrations \
      $kit/incoming/.kit/upload-id $kit/ \
    && rm -rf $kit/incoming/.kit" || die "upload failed"
}

# The whole bundle, the kit's own files included, stays in .kit/dryrun; the plan deletes it.
upload_dry_run_bundle() {
  local stage=$1 target
  target=$(printf '%q' "$REMOTE_DIR/.kit/dryrun")
  info "uploading a dry-run copy to $TARGET_USER@$TARGET_HOST:$REMOTE_DIR/.kit/dryrun"
  tar -C "$stage" -czf - . | ssh_target "umask 077 && rm -rf $target && mkdir -p $target && tar -xzf - -C $target" \
    || die "upload failed"
}

registry_hint() {
  [[ -z ${KIT_REGISTRY_TOKEN:-} && -z ${GITHUB_ACTIONS:-} ]] || return 0
  grep -qE 'image:[[:space:]]*"?ghcr\.io/' "$PROJECT_DIR/$COMPOSE_FILE" || return 0
  info "no KIT_REGISTRY_TOKEN: the server pulls with whatever registry login it already has (see kit status)"
}

cmd_deploy() {
  local tag="" tag_given=0 dry_run=0 json=0
  while (($#)); do
    case $1 in
      --tag) tag=${2:-}; tag_given=1; shift 2 || die "--tag needs a value" ;;
      --dry-run) dry_run=1; shift ;;
      --json) json=1; shift ;;
      *) die "unknown option for deploy: $1" ;;
    esac
  done
  ((json && !dry_run)) && die "--json is only supported with --dry-run"
  ((json)) && need_json
  if ((tag_given)); then
    [[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || die "--tag must be a valid image tag (got '$tag')"
  fi

  run_check || die "fix the problems above before deploying"
  if [[ -n $tag ]] && ! grep -qF '${IMAGE_TAG' "$PROJECT_DIR/$COMPOSE_FILE"; then
    die "--tag $tag has no effect: $COMPOSE_FILE never uses \${IMAGE_TAG} (deploy without --tag)"
  fi
  require_target
  need tar

  local stage
  stage=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf -- '$stage'" EXIT
  render_stage "$stage"

  if ((dry_run)); then
    upload_dry_run_bundle "$stage"
    info "dry run: nothing is pulled, migrated, recreated or installed"
    local app_dir
    if [[ $REMOTE_DIR == /* ]]; then app_dir=$(printf '%q' "$REMOTE_DIR"); else app_dir=\$HOME/$(printf '%q' "$REMOTE_DIR"); fi
    local -a plan_args=()
    [[ -n $tag ]] && plan_args+=("$tag")
    ((json)) && plan_args+=(--json)
    KIT_REMOTE_SCRIPT=$REMOTE_DIR/.kit/dryrun/.kit/remote.sh \
      KIT_REMOTE_PREFIX="KIT_APP_DIR=$app_dir KIT_INCOMING=.kit/dryrun " \
      remote_run plan ${plan_args[@]+"${plan_args[@]}"}
    return
  fi
  # The deploy checks this id under its lock, so it refuses a bundle another upload replaced.
  local upload_id
  upload_id=$(random_secret hex32)
  printf '%s\n' "$upload_id" >"$stage/.kit/upload-id"
  upload_bundle "$stage"
  registry_hint
  info "deploying ${tag:-the images named in $COMPOSE_FILE}"
  KIT_REMOTE_PREFIX="$(actor_prefix)KIT_UPLOAD_ID=$upload_id " remote_run deploy ${tag:+"$tag"}
}

cmd_rollback() {
  (($# == 0)) || die "rollback takes no arguments besides --env"
  require_valid_manifest
  require_target
  KIT_REMOTE_PREFIX=$(actor_prefix) remote_run rollback
}

cmd_status() {
  local json=0
  while (($#)); do
    case $1 in
      --json) json=1; shift ;;
      *) die "unknown option for status: $1" ;;
    esac
  done
  require_valid_manifest
  require_target
  local script
  script=$(printf '%q' "$REMOTE_DIR/.kit/remote.sh")
  if ((!json)); then
    ssh_target "bash $script status" </dev/null
    return
  fi
  need_json
  local out
  if out=$(ssh_target "bash $script status --json" </dev/null 2>/dev/null); then
    printf '%s\n' "$out"
    return 0
  fi
  # An older installed remote.sh rejects --json. Fall back to its text status so a TUI can
  # show it, with a field that says why the structured fields are absent.
  local text
  if ! text=$(ssh_target "bash $script status" </dev/null); then
    return 1
  fi
  jq -n --argjson schema "$SCHEMA_VERSION" --arg text "$text" \
    '{schema_version: $schema, fallback: "text", text: $text}'
}

# Runs compose directly rather than through .kit/remote.sh, so it also works on a server the
# kit has never deployed to. Output goes to stdout untouched, for grep and friends.
cmd_logs() {
  local args=() services=() service
  while (($#)); do
    case $1 in
      -f | --follow | -t | --timestamps | --no-log-prefix) args+=("$1"); shift ;;
      -n | --tail | --since | --until)
        [[ -n ${2:-} ]] || die "$1 needs a value"
        args+=("$1" "$2"); shift 2 ;;
      --tail=* | --since=* | --until=*) args+=("$1"); shift ;;
      -*) die "unknown option for logs: $1" ;;
      *) services+=("$1"); shift ;;
    esac
  done
  require_valid_manifest
  local compose=$PROJECT_DIR/$COMPOSE_FILE
  [[ -f $compose ]] || die "compose file not found: $COMPOSE_FILE"
  for service in "${services[@]+"${services[@]}"}"; do
    SERVICE=$service yq -e '.services | has(strenv(SERVICE))' "$compose" >/dev/null 2>&1 \
      || die "no service '$service' in $COMPOSE_FILE (services: $(yq '.services | keys | join(" ")' "$compose"))"
  done
  require_target

  local remote_cmd arg
  remote_cmd="cd $(printf '%q' "$REMOTE_DIR") && docker compose -f $(printf '%q' "$COMPOSE_FILE") logs"
  for arg in "${args[@]+"${args[@]}"}" "${services[@]+"${services[@]}"}"; do
    remote_cmd+=" $(printf '%q' "$arg")"
  done
  # A terminal on both ends gets colours and a Ctrl-C that stops compose on the server; piped
  # output stays free of the carriage returns a remote terminal would add.
  if [[ -t 0 && -t 1 ]]; then
    KIT_SSH_OPTS="${KIT_SSH_OPTS:-} -o RequestTTY=force" ssh_target "$remote_cmd"
  else
    ssh_target "$remote_cmd" </dev/null
  fi
}
