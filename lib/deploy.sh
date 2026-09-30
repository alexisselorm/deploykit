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
    rm -rf -- "$out"
  elif [[ -e $out && -n $(ls -A -- "$out") ]]; then
    die "--out directory must be empty or absent: $out"
  fi
  render_stage "$out"
  ok "rendered $KIT_ENV into $out"
}

require_target() {
  [[ -n $TARGET_HOST ]] || die "no server for $KIT_ENV: set VPS_HOST or environments.$KIT_ENV.host in $MANIFEST_REL"
  [[ -n $TARGET_USER ]] || die "no SSH user for $KIT_ENV: set VPS_USER or environments.$KIT_ENV.user in $MANIFEST_REL"
  [[ $TARGET_PORT =~ ^[0-9]+$ ]] || die "invalid SSH port: $TARGET_PORT"
  need ssh
}

ssh_target() {
  # shellcheck disable=SC2086 # KIT_SSH_OPTS is a list of options by design
  ssh -p "$TARGET_PORT" -o BatchMode=yes ${KIT_SSH_OPTS:-} "$TARGET_USER@$TARGET_HOST" "$@"
}

# The registry token travels over the SSH session's stdin so it never appears in argv on either side.
remote_run() {
  local action=$1; shift
  local remote_cmd
  remote_cmd="bash $(printf '%q' "$REMOTE_DIR/.kit/remote.sh") $action $*"
  if [[ -n ${KIT_REGISTRY_TOKEN:-} ]]; then
    [[ ${KIT_REGISTRY_USER:-} =~ ^[A-Za-z0-9._-]+$ ]] || die "KIT_REGISTRY_USER must be set with KIT_REGISTRY_TOKEN"
    local registry=${KIT_REGISTRY:-ghcr.io}
    [[ $registry =~ ^[A-Za-z0-9.:-]+$ ]] || die "invalid KIT_REGISTRY: $registry"
    printf '%s' "$KIT_REGISTRY_TOKEN" | ssh_target "$remote_cmd --login $registry $KIT_REGISTRY_USER"
  else
    ssh_target "$remote_cmd" </dev/null
  fi
}

cmd_deploy() {
  local tag="" tag_given=0
  while (($#)); do
    case $1 in
      --tag) tag=${2:-}; tag_given=1; shift 2 || die "--tag needs a value" ;;
      *) die "unknown option for deploy: $1" ;;
    esac
  done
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

  local dir
  dir=$(printf '%q' "$REMOTE_DIR")
  info "uploading to $TARGET_USER@$TARGET_HOST:$REMOTE_DIR"
  tar -C "$stage" -czf - . | ssh_target "umask 077 && mkdir -p $dir && tar -xzf - -C $dir" \
    || die "upload failed"

  info "deploying ${tag:-the images named in $COMPOSE_FILE}"
  remote_run deploy ${tag:+"$tag"}
}

cmd_rollback() {
  (($# == 0)) || die "rollback takes no arguments besides --env"
  require_valid_manifest
  require_target
  remote_run rollback
}

cmd_status() {
  (($# == 0)) || die "status takes no arguments besides --env"
  require_valid_manifest
  require_target
  ssh_target "bash $(printf '%q' "$REMOTE_DIR/.kit/remote.sh") status" </dev/null
}
