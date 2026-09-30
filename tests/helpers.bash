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
while [[ $1 == -* ]]; do shift 2; done
shift
printf '%s\n' "$*" >>"$REMOTE_HOME/.ssh-argv"
cd "$REMOTE_HOME" && exec bash -c "$*"
EOF

  # A small model of the docker daemon: image refs map to ids, services map to the id they
  # run. An unpinned `up` runs id-<build>-<service>, where <build> is FAKE_BUILD_<service>,
  # else FAKE_BUILD, else IMAGE_TAG, else "latest"; FAIL_BUILD makes that build unhealthy.
  cat >"$SHIMS/docker" <<'EOF'
#!/usr/bin/env bash
printf 'IMAGE_TAG=%s %s\n' "${IMAGE_TAG:-}" "$*" >>"$DOCKER_LOG"
key() { printf '%s' "${1//[\/:]/_}"; }
resolve() {
  if [[ $1 == id-* ]]; then echo "$1"; else cat "$FAKE_DOCKER/images/$(key "$1")" 2>/dev/null; fi
}
build_of() { local v="FAKE_BUILD_$1"; echo "${!v:-${FAKE_BUILD:-${IMAGE_TAG:-latest}}}"; }

if [[ $1 == compose ]]; then
  shift
  pin=""
  while [[ $1 == -f ]]; do [[ $2 == *pinned.yml ]] && pin=$2; shift 2; done
  sub=$1; shift
  case $sub in
    version) exit 0 ;;
    config) printf '%s\n' $FAKE_SERVICES ;;
    pull | logs) exit 0 ;;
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
      if [[ -n $pin ]]; then
        svc=""
        while IFS= read -r line; do
          if [[ $line =~ ^\ \ ([A-Za-z0-9_.-]+):$ ]]; then svc=${BASH_REMATCH[1]}
          elif [[ $line =~ ^\ \ \ \ image:\ (.+)$ ]]; then
            id=$(resolve "${BASH_REMATCH[1]}") || exit 1
            [[ -n $id ]] || exit 1
            echo "$id" >"$FAKE_DOCKER/running/$svc"
          fi
        done <"$pin"
        exit 0
      fi
      for svc in $FAKE_SERVICES; do echo "id-$(build_of "$svc")-$svc" >"$FAKE_DOCKER/running/$svc"; done
      for svc in $FAKE_SERVICES; do [[ $(build_of "$svc") != "${FAIL_BUILD:-}" ]] || exit 1; done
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
running() { cat "$FAKE_DOCKER/running/$1"; }
release() { cat "$FAKE_DOCKER/images/deploykit_sample-app_$1-$2" 2>/dev/null; }
