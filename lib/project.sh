# shellcheck shell=bash

MANIFEST_REL=deploy/manifest.yml

ERRORS=()
error() { ERRORS+=("$*"); }

is_safe_relpath() {
  local path=$1
  [[ -n $path && $path != /* && $path != *$'\n'* ]] || return 1
  [[ /$path/ != */../* && /$path/ != */./* ]]
}

mq() { yq "$1" "$MANIFEST"; }

normalize_path() {
  local path=${1#./}
  while [[ $path == ./* ]]; do path=${path#./}; done
  printf '%s' "$path"
}

# The env files a stack reads on the server: the root .env compose interpolates from, every
# env_file in the compose file, and any extras the manifest names.
discover_env_files() {
  local compose=$PROJECT_DIR/$COMPOSE_FILE path
  declare -A seen=()
  ENV_FILES=(.env)
  seen[.env]=1
  [[ -f $compose ]] || return 0
  while IFS= read -r path; do
    [[ -n $path ]] || continue
    path=$(normalize_path "$path")
    [[ -v seen[$path] ]] && continue
    seen[$path]=1
    ENV_FILES+=("$path")
  done < <(yq '(.services[].env_file | select(tag == "!!str")),
    (.services[].env_file | select(tag == "!!seq") | .[] | select(tag == "!!str")),
    (.services[].env_file | select(tag == "!!seq") | .[] | select(tag == "!!map") | .path)' "$compose" 2>/dev/null)
  while IFS= read -r path; do
    [[ -n $path ]] || continue
    path=$(normalize_path "$path")
    [[ -v seen[$path] ]] && continue
    seen[$path]=1
    ENV_FILES+=("$path")
  done < <(mq '.env_files // [] | .[]')
}

encrypted_path() { printf 'deploy/%s/%s.sops' "$KIT_ENV" "$1"; }

load_manifest() {
  MANIFEST=$PROJECT_DIR/$MANIFEST_REL
  [[ -f $MANIFEST ]] || die "$PROJECT_DIR is not set up for deploykit yet: no $MANIFEST_REL (run: kit init --server own|shared --recipient <age key>)"
  yq '.' "$MANIFEST" >/dev/null 2>&1 || die "$MANIFEST_REL is not valid YAML"

  local version
  version=$(mq '.version // ""')
  [[ $version == 2 ]] || die "$MANIFEST_REL: version '$version' is not supported by deploykit $KIT_VERSION (expects 2)"

  [[ $KIT_ENV =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid environment name: $KIT_ENV"

  PROJECT=$(mq '.project // ""')
  [[ $PROJECT =~ ^[a-z0-9][a-z0-9_-]*$ ]] \
    || error "project must be lowercase letters, digits, '_' and '-' (got '$PROJECT')"
  if [[ $KIT_ENV == prod ]]; then APP=$PROJECT; else APP=$PROJECT-$KIT_ENV; fi

  COMPOSE_FILE=$(mq '.compose // "docker-compose.prod.yml"')
  [[ $COMPOSE_FILE =~ ^[A-Za-z0-9._-]+$ ]] \
    || error "compose must be a file name in the project root (got '$COMPOSE_FILE')"

  TRAEFIK=$(mq '.traefik // "external"')
  [[ $TRAEFIK == external || $TRAEFIK == bundled ]] \
    || error "traefik must be 'external' (joins traefik-public) or 'bundled' (compose runs Traefik), got '$TRAEFIK'"

  WAIT_TIMEOUT=$(mq '.deploy.wait_timeout // 120')
  [[ $WAIT_TIMEOUT =~ ^[1-9][0-9]*$ ]] || error "deploy.wait_timeout must be a positive integer"

  if [[ $(mq ".environments | has(\"$KIT_ENV\")") != true ]]; then
    die "$MANIFEST_REL has no environments.$KIT_ENV (run: kit init --env $KIT_ENV --server own|shared --recipient <age key>)"
  fi
  local envq=".environments.\"$KIT_ENV\""
  SERVER=$(mq "$envq.server // \"\"")
  [[ $SERVER == own || $SERVER == shared ]] \
    || error "environments.$KIT_ENV.server must be 'own' or 'shared' (got '$SERVER')"
  if [[ $TRAEFIK == bundled && $SERVER == shared ]]; then
    error "traefik: bundled cannot run on a shared server; other tenants' Traefik already owns ports 80/443"
  fi

  # Compose names the stack after this directory, and stacks pin container_name, so it must
  # match wherever the project already runs.
  REMOTE_DIR=$(mq "$envq.dir // \"\"")
  [[ -n $REMOTE_DIR ]] || REMOTE_DIR=apps/$APP
  REMOTE_DIR=${REMOTE_DIR%/}
  if [[ ! $REMOTE_DIR =~ ^/?[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ || /$REMOTE_DIR/ == */../* || /$REMOTE_DIR/ == */./* ]]; then
    error "environments.$KIT_ENV.dir not allowed: '$REMOTE_DIR'"
  fi

  TARGET_HOST=${VPS_HOST:-$(mq "$envq.host // \"\"")}
  TARGET_USER=${VPS_USER:-${VPS_USERNAME:-$(mq "$envq.user // \"\"")}}
  TARGET_PORT=${VPS_PORT:-$(mq "$envq.port // 22")}

  local path
  mapfile -t EXTRA_FILES < <(mq '.files // [] | .[]')
  for path in "${EXTRA_FILES[@]}"; do
    is_safe_relpath "$path" || { error "file path not allowed: '$path'"; continue; }
    [[ -f $PROJECT_DIR/$path ]] || error "file not found: $path"
  done

  MIGRATE_SERVICES=() MIGRATE_COMMANDS=()
  local count i service command
  count=$(mq '.migrate // [] | length')
  for ((i = 0; i < count; i++)); do
    service=$(mq ".migrate[$i].service // \"\"")
    command=$(mq ".migrate[$i].command // \"\"")
    [[ $service =~ ^[A-Za-z0-9._-]+$ ]] || error "migrate[$i].service is missing or invalid"
    [[ -n $command && $command != *$'\n'* && $command != *$'\t'* ]] \
      || error "migrate[$i].command must be a single non-empty line"
    MIGRATE_SERVICES+=("$service") MIGRATE_COMMANDS+=("$command")
  done

  MATCH_GROUPS=()
  local group
  while IFS= read -r group; do
    [[ -n $group ]] || continue
    MATCH_GROUPS+=("$group")
    local member
    for member in $group; do
      [[ $member =~ ^[^:]+:[A-Za-z_][A-Za-z0-9_]*$ ]] || error "match entry must be <env file>:<KEY>, got '$member'"
    done
  done < <(mq '.match // [] | .[] | join(" ")')

  mapfile -t ALLOW_MISSING < <(mq '.allow_missing // [] | .[]')

  discover_env_files
  for path in "${ENV_FILES[@]}"; do
    is_safe_relpath "$path" || error "env file path not allowed: '$path'"
  done
}

require_valid_manifest() {
  load_manifest
  if ((${#ERRORS[@]})); then
    local e
    for e in "${ERRORS[@]}"; do err "$e"; done
    die "$MANIFEST_REL has ${#ERRORS[@]} problem(s)"
  fi
}

is_managed_env_file() {
  local p
  for p in "${ENV_FILES[@]}"; do [[ $p == "$1" ]] && return 0; done
  return 1
}
