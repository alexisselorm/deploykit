# shellcheck shell=bash

bats_require_minimum_version 1.5.0

KIT_REPO=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
FIXTURE=$KIT_REPO/tests/fixtures/server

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

# The example's prod environment, with values imported from the fixture server directory.
init_env() {
  kit init --recipient "$RECIPIENT" 2>/dev/null
  kit env import "$FIXTURE" 2>/dev/null
}

decrypted() { sops decrypt --input-type dotenv --output-type dotenv "deploy/${2:-prod}/$1.sops"; }
value_of() { decrypted "$1" | grep "^$2=" | cut -d= -f2-; }

# Fake server: ssh runs the command locally inside $REMOTE_HOME.
setup_fake_server() {
  REMOTE_HOME=$BATS_TEST_TMPDIR/remote
  SHIMS=$BATS_TEST_TMPDIR/shims
  DOCKER_LOG=$BATS_TEST_TMPDIR/docker.log
  FAKE_DOCKER=$BATS_TEST_TMPDIR/fake-docker
  mkdir -p "$REMOTE_HOME" "$SHIMS" "$FAKE_DOCKER/images" "$FAKE_DOCKER/running"
  : >"$DOCKER_LOG"
  export REMOTE_HOME DOCKER_LOG FAKE_DOCKER
  export FAKE_SERVICES="api worker web db"

  cat >"$SHIMS/ssh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$REMOTE_HOME/.ssh-options"
while [[ $1 == -* && $1 != -- ]]; do shift 2; done
[[ $1 == -- ]] && shift
shift
printf '%s\n' "$*" >>"$REMOTE_HOME/.ssh-argv"
cd "$REMOTE_HOME" && HOME=$REMOTE_HOME exec bash -c "$*"
EOF

  # A small model of the docker daemon. Image refs map to ids; services map to the id their
  # container runs. A service's ref is ghcr.io/example/sample-app/<svc>:${IMAGE_TAG:-latest}.
  # `pull` points each ref at id-<build>-<svc>, where <build> is FAKE_BUILD_<svc>, else
  # FAKE_BUILD, else IMAGE_TAG, else "latest". `up` recreates a service only when its ref now
  # names a different id, logging it to $FAKE_DOCKER/recreated; FAIL_BUILD marks a build that
  # never becomes healthy.
  cat >"$SHIMS/docker" <<'EOF'
#!/usr/bin/env bash
printf 'IMAGE_TAG=%s %s\n' "${IMAGE_TAG:-}" "$*" >>"$DOCKER_LOG"
key() { printf '%s' "${1//[\/:]/_}"; }
resolve() {
  if [[ $1 == id-* ]]; then echo "$1"; else cat "$FAKE_DOCKER/images/$(key "$1")" 2>/dev/null; fi
}
build_of() { local v="FAKE_BUILD_$1"; echo "${!v:-${FAKE_BUILD:-${IMAGE_TAG:-latest}}}"; }
ref_of() {
  if [[ -n ${FAKE_PUBLIC_REFS:-} ]]; then echo "$1:15-alpine"; else echo "ghcr.io/example/sample-app/$1:${IMAGE_TAG:-latest}"; fi
}

if [[ $1 == compose ]]; then
  shift
  dry=""
  while [[ $1 == -* ]]; do
    case $1 in
      --dry-run) dry=1; shift ;;
      *) shift 2 ;;
    esac
  done
  sub=$1; shift
  case $sub in
    version) exit 0 ;;
    config)
      if [[ ${1:-} == --services ]]; then printf '%s\n' $FAKE_SERVICES
      elif [[ ${1:-} == --images ]]; then
        # Real compose lists a service's dependencies too, and first.
        [[ $2 == db ]] || ref_of db
        ref_of "$2"
      elif [[ ${1:-} == --format ]]; then
        printf '{\n  "name": "%s",\n  "services": {\n' "$(basename "$PWD")"
        for svc in $FAKE_SERVICES; do
          printf '    "%s": {\n      "command": null,\n      "image": "%s"\n    },\n' "$svc" "$(ref_of "$svc")"
        done
        printf '  }\n}\n'
      else echo "name: $(basename "$PWD")"; fi
      exit 0 ;;
    pull)
      # The deploy dies here, after swapping its files in, as a dropped connection would leave it.
      [[ -z ${KILL_AT_PULL:-} ]] || kill -9 "$PPID"
      [[ -z ${FAIL_PULL:-} ]] || exit 1
      targets=("$@"); ((${#targets[@]})) || targets=($FAKE_SERVICES)
      for svc in "${targets[@]}"; do
        echo "id-$(build_of "$svc")-$svc" >"$FAKE_DOCKER/images/$(key "$(ref_of "$svc")")"
        echo "$svc" >>"$FAKE_DOCKER/pulled"
      done
      exit 0 ;;
    logs) printf 'logs %s\n' "$*"; exit 0 ;;
    run) [[ -z ${FAIL_MIGRATION:-} ]]; exit ;;
    ps)
      if [[ ${1:-} == -q ]]; then
        if [[ -n ${2:-} ]]; then
          [[ -f $FAKE_DOCKER/running/$2 ]] && echo "c-$2"
        else
          for f in "$FAKE_DOCKER"/running/*; do [[ -f $f ]] && echo "c-${f##*/}"; done
        fi
      fi
      exit 0 ;;
    up)
      if [[ $PWD == */apps/traefik ]]; then echo started >"$FAKE_DOCKER/traefik"; exit 0; fi
      norecreate="" pull=missing targets=()
      while (($#)); do
        case $1 in
          --no-recreate) norecreate=1; shift ;;
          --pull) pull=$2; shift 2 ;;
          --wait-timeout) shift 2 ;;
          -*) shift ;;
          *) targets+=("$1"); shift ;;
        esac
      done
      ((${#targets[@]})) || targets=($FAKE_SERVICES)
      for svc in "${targets[@]}"; do
        ref=$(ref_of "$svc")
        id=$(resolve "$ref")
        if [[ -z $id ]]; then
          [[ $pull != never ]] || exit 1
          id="id-$(build_of "$svc")-$svc"
          [[ -n $dry ]] || echo "$id" >"$FAKE_DOCKER/images/$(key "$ref")"
        fi
        current=$(cat "$FAKE_DOCKER/running/$svc" 2>/dev/null)
        [[ -n $norecreate && -n $current ]] && continue
        if [[ -n $dry ]]; then
          if [[ -z $current ]]; then action=Create; elif [[ $current != "$id" ]]; then action=Recreate; else action=Running; fi
          echo " Container sample-app-$svc $action"
        elif [[ $current != "$id" ]]; then
          echo "$id" >"$FAKE_DOCKER/running/$svc"
          echo "$svc" >>"$FAKE_DOCKER/recreated"
        fi
      done
      [[ -z $dry && -n ${FAIL_BUILD:-} ]] || exit 0
      for svc in "${targets[@]}"; do
        [[ $(cat "$FAKE_DOCKER/running/$svc") != *"-$FAIL_BUILD-"* ]] || exit 1
      done
      exit 0 ;;
  esac
  exit 0
fi

case "$1 ${2:-}" in
  "network inspect") [[ -z ${NO_TRAEFIK:-} || -f $FAKE_DOCKER/network ]] ;;
  "network create") touch "$FAKE_DOCKER/network" ;;
  "ps --format") [[ -z ${PORT_443_TAKEN:-} ]] || echo "other-proxy 0.0.0.0:443->443/tcp" ;;
  "login "*) printf 'token=%s\n' "$(cat)" >>"$DOCKER_LOG" ;;
  "logout "*) exit 0 ;;
  "manifest inspect") [[ -z ${NO_REGISTRY_LOGIN:-} ]] ;;
  "inspect --format") cat "$FAKE_DOCKER/running/${4#c-}" ;;
  "image inspect")
    if [[ $3 == --format ]]; then id=$(resolve "$5"); [[ -n $id ]] && echo "$id"
    else id=$(resolve "$3"); [[ -n $id ]]; fi ;;
  "image prune") exit 0 ;;
  "tag "*) id=$(resolve "$2") && [[ -n $id ]] && echo "$id" >"$FAKE_DOCKER/images/$(key "$3")" ;;
  "rmi "*) rm -f "$FAKE_DOCKER/images/$(key "$2")" ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$SHIMS/ssh" "$SHIMS/docker"
  export PATH=$SHIMS:$PATH
  export VPS_HOST=test.invalid VPS_USER=deploy
}

# A server whose app directory already holds the fixture env files, as a live one would.
seed_remote_app() {
  mkdir -p "$REMOTE_HOME/$APP_DIR_REL"
  cp -R "$FIXTURE/." "$REMOTE_HOME/$APP_DIR_REL/"
}

APP_DIR_REL=apps/sample-app
remote_state() { cat "$REMOTE_HOME/$APP_DIR_REL/.kit/state/$1" 2>/dev/null; }
recreated() { cat "$FAKE_DOCKER/recreated" 2>/dev/null; }
forget_recreations() { rm -f "$FAKE_DOCKER/recreated" "$FAKE_DOCKER/pulled"; }
running() { cat "$FAKE_DOCKER/running/$1"; }
release() { cat "$FAKE_DOCKER/images/deploykit_sample-app_$1-$2" 2>/dev/null; }
