# shellcheck shell=bash

bats_require_minimum_version 1.5.0

KIT_REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)

setup_project() {
  export HOME=$BATS_TEST_TMPDIR/home
  mkdir -p "$HOME"
  PROJECT=$BATS_TEST_TMPDIR/project
  cp -R "$KIT_REPO/examples/sample-app" "$PROJECT"
  git -C "$PROJECT" init -q

  age-keygen -o "$BATS_TEST_TMPDIR/age.key" 2>/dev/null
  export SOPS_AGE_KEY_FILE=$BATS_TEST_TMPDIR/age.key
  RECIPIENT=$(age-keygen -y "$SOPS_AGE_KEY_FILE")
  cd "$PROJECT" || return
}

kit() { "$KIT_REPO/bin/kit" "$@"; }

init_secrets() {
  local env=${1:-prod}
  kit secrets init --env "$env" --recipient "$RECIPIENT" 2>/dev/null
  kit secrets fill --env "$env" 2>/dev/null
  printf 'smtp-pass' | kit secrets set SMTP_PASSWORD --env "$env" 2>/dev/null
  printf 'example.com' | kit secrets set FRONTEND_DOMAIN --env "$env" 2>/dev/null
}

secret_value() {
  sops decrypt --extract "[\"$1\"]" "deploy/secrets.${2:-prod}.sops.yaml"
}

# Fake server: ssh runs the command locally inside $REMOTE_HOME, docker only records calls.
setup_fake_server() {
  REMOTE_HOME=$BATS_TEST_TMPDIR/remote
  SHIMS=$BATS_TEST_TMPDIR/shims
  DOCKER_LOG=$BATS_TEST_TMPDIR/docker.log
  mkdir -p "$REMOTE_HOME" "$SHIMS"
  : >"$DOCKER_LOG"
  export REMOTE_HOME DOCKER_LOG

  cat >"$SHIMS/ssh" <<'EOF'
#!/usr/bin/env bash
while [[ $1 == -* ]]; do shift 2; done
shift
printf '%s\n' "$*" >>"$REMOTE_HOME/.ssh-argv"
cd "$REMOTE_HOME" && exec bash -c "$*"
EOF

  cat >"$SHIMS/docker" <<'EOF'
#!/usr/bin/env bash
printf 'IMAGE_TAG=%s %s\n' "${IMAGE_TAG:-}" "$*" >>"$DOCKER_LOG"
case "$*" in
  "compose version") exit 0 ;;
  "network inspect traefik-public") [[ -z ${NO_TRAEFIK:-} ]] ;;
  login*) printf 'token=%s\n' "$(cat)" >>"$DOCKER_LOG" ;;
  *" up "*) [[ ${IMAGE_TAG:-} != "${FAIL_TAG:-}" ]] ;;
  *" run "*) [[ -z ${FAIL_MIGRATION:-} ]] ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$SHIMS/ssh" "$SHIMS/docker"
  export PATH=$SHIMS:$PATH
  export VPS_HOST=test.invalid VPS_USER=deploy
}

remote_state() { cat "$REMOTE_HOME/apps/sample-app/.kit/state/$1" 2>/dev/null; }
