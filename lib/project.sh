# shellcheck shell=bash

MANIFEST_REL=deploy/manifest.yml

ERRORS=()
error() { ERRORS+=("$*"); }

is_safe_relpath() {
  local path=$1
  [[ -n $path && $path != /* && $path != *$'\n'* ]] || return 1
  [[ /$path/ != */../* && /$path/ != */./* ]]
}

# A repo can commit symlinks, so a path that is safe as text can still lead outside the
# project; following one would read or overwrite the operator's own files.
has_symlink() {
  local rest=$1 cur=$PROJECT_DIR
  while [[ -n $rest ]]; do
    cur+=/${rest%%/*}
    [[ -L $cur ]] && return 0
    [[ $rest == */* ]] && rest=${rest#*/} || rest=""
  done
  return 1
}

mq() { yq "$1" "$MANIFEST"; }

normalize_path() {
  local path=${1#./}
  while [[ $path == ./* ]]; do path=${path#./}; done
  printf '%s' "$path"
}

# The env files a stack reads on the server: the root .env compose interpolates from, every
# env_file in the compose file, and any extras the manifest names. A compose file is optional
# when every reference to it says required: false, as Docker then starts without it.
discover_env_files() {
  local compose=$PROJECT_DIR/$COMPOSE_FILE path required
  declare -A seen=() needed=()
  ENV_FILES=(.env)
  seen[.env]=1
  declare -gA OPTIONAL_ENV_FILES=()
  if [[ -f $compose ]]; then
    while IFS=$'\t' read -r path required; do
      [[ -n $path ]] || continue
      path=$(normalize_path "$path")
      [[ $required == false ]] || needed[$path]=1
      [[ -v seen[$path] ]] && continue
      seen[$path]=1
      ENV_FILES+=("$path")
    done < <(yq '(.services[].env_file | select(tag == "!!str") | . + "\ttrue"),
      (.services[].env_file | select(tag == "!!seq") | .[] | select(tag == "!!str") | . + "\ttrue"),
      (.services[].env_file | select(tag == "!!seq") | .[] | select(tag == "!!map") | .path + "\t" + (.required | tostring))' "$compose" 2>/dev/null)
    for path in "${ENV_FILES[@]:1}"; do
      [[ -v needed[$path] ]] || OPTIONAL_ENV_FILES[$path]=1
    done
  fi
  while IFS= read -r path; do
    [[ -n $path ]] || continue
    path=$(normalize_path "$path")
    unset 'OPTIONAL_ENV_FILES[$path]'
    [[ -v seen[$path] ]] && continue
    seen[$path]=1
    ENV_FILES+=("$path")
  done < <(mq '.env_files // [] | .[]')
}

is_optional_env_file() { [[ -v OPTIONAL_ENV_FILES[$1] ]]; }

# An optional env file this environment does not set: every command treats it as absent on purpose.
is_unset_optional() { is_optional_env_file "$1" && [[ ! -f $PROJECT_DIR/$(encrypted_path "$1") ]]; }

encrypted_path() { printf 'deploy/%s/%s.sops' "$KIT_ENV" "$1"; }

load_manifest() {
  MANIFEST=$PROJECT_DIR/$MANIFEST_REL
  [[ -f $MANIFEST ]] || die "$PROJECT_DIR is not set up for deploykit yet: no $MANIFEST_REL (run: kit init --server own|shared --recipient <age key>)"
  yq '.' "$MANIFEST" >/dev/null 2>&1 || die "$MANIFEST_REL is not valid YAML"

  local version
  version=$(mq '.version // ""')
  [[ $version == 2 ]] || die "$MANIFEST_REL: version '$version' is not supported by deploykit $KIT_VERSION (expects 2)"

  [[ $KIT_ENV =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid environment name: $KIT_ENV"

  # An older kit that silently ignored a newer key would, for example, recreate services the
  # manifest protects; refusing unknown keys makes the version mismatch visible instead.
  local unknown
  unknown=$(mq 'keys | .[] | select(. as $k | ["version","project","compose","traefik","migrate","match","allow_missing","files","env_files","protected","deploy","environments"] | any_c(. == $k) | not)'
    mq '.deploy // {} | keys | .[] | select(. as $k | ["wait_timeout"] | any_c(. == $k) | not) | "deploy." + .'
    mq '.environments // {} | to_entries | .[] | .key as $e | .value // {} | keys | .[] | select(. as $k | ["server","dir","host","user","port"] | any_c(. == $k) | not) | "environments." + $e + "." + .')
  if [[ -n $unknown ]]; then
    die "$MANIFEST_REL uses $(paste -sd, <<<"$unknown"), which deploykit $KIT_VERSION does not know (update the kit, or fix the spelling)"
  fi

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

  # The manifest wins over VPS_* so the target is always readable in the repository; the
  # variables only fill what the manifest leaves out. CI secrets and shell exports are
  # invisible, which is how a stale one used to redirect deploys unnoticed.
  resolve_target_field TARGET_HOST host "" VPS_HOST
  resolve_target_field TARGET_USER user "" VPS_USER VPS_USERNAME
  resolve_target_field TARGET_PORT port 22 VPS_PORT

  mapfile -t PROTECTED < <(mq '.protected // [] | .[]')
  local p
  for p in "${PROTECTED[@]}"; do
    [[ $p =~ ^[A-Za-z0-9._-]+$ ]] || error "protected entry is not a service name: '$p'"
  done

  local path
  mapfile -t EXTRA_FILES < <(mq '.files // [] | .[]')
  for path in "${EXTRA_FILES[@]}"; do
    is_safe_relpath "$path" || { error "file path not allowed: '$path'"; continue; }
    if has_symlink "$path"; then error "file path goes through a symlink: $path"; continue; fi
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
  if has_symlink "$COMPOSE_FILE"; then error "$COMPOSE_FILE is a symlink"; fi
  local p
  for path in "${ENV_FILES[@]}"; do
    is_safe_relpath "$path" || { error "env file path not allowed: '$path'"; continue; }
    for p in "$path.example" "$(encrypted_path "$path")"; do
      if has_symlink "$p"; then error "env file path goes through a symlink: $p"; fi
    done
  done
}

declare -gA TARGET_SOURCE=()
resolve_target_field() {
  local var=$1 field=$2 default=$3 from_manifest env_name env_value=""
  shift 3
  from_manifest=$(mq ".environments.\"$KIT_ENV\".$field // \"\"")
  for env_name in "$@"; do
    if [[ -n ${!env_name:-} ]]; then env_value=${!env_name}; break; fi
  done
  if [[ -n $from_manifest ]]; then
    printf -v "$var" '%s' "$from_manifest"
    TARGET_SOURCE[$field]=manifest
    if [[ -n $env_value && $env_value != "$from_manifest" ]]; then
      warn "$env_name is set but environments.$KIT_ENV.$field in $MANIFEST_REL ($from_manifest) is used"
    fi
  elif [[ -n $env_value ]]; then
    printf -v "$var" '%s' "$env_value"
    TARGET_SOURCE[$field]=$env_name
  else
    printf -v "$var" '%s' "$default"
    TARGET_SOURCE[$field]=default
  fi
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
