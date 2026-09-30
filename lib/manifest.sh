# shellcheck shell=bash

MANIFEST_REL=deploy/manifest.yml
BUILTIN_VARS=(KIT_PROJECT KIT_ENV KIT_APP)

ERRORS=()
error() { ERRORS+=("$*"); }

is_safe_relpath() {
  local path=$1
  [[ -n $path && $path != /* && $path != *$'\n'* ]] || return 1
  [[ /$path/ != */../* && /$path/ != */./* ]]
}

mq() { yq "$1" "$MANIFEST"; }

load_manifest() {
  MANIFEST=$PROJECT_DIR/$MANIFEST_REL
  [[ -f $MANIFEST ]] || die "$PROJECT_DIR is not set up for deploykit yet: no $MANIFEST_REL (run /dockerize, or see the README's project contract)"
  yq '.' "$MANIFEST" >/dev/null 2>&1 || die "$MANIFEST_REL is not valid YAML"

  local version
  version=$(mq '.version // ""')
  [[ $version == 1 ]] || die "$MANIFEST_REL: unsupported version '$version' (this kit supports 1)"

  [[ $KIT_ENV =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid environment name: $KIT_ENV"

  PROJECT=$(mq '.project // ""')
  [[ $PROJECT =~ ^[a-z0-9][a-z0-9_-]*$ ]] \
    || error "project must be lowercase letters, digits, '_' and '-' (got '$PROJECT')"

  if [[ $KIT_ENV == prod ]]; then APP=$PROJECT; else APP=$PROJECT-$KIT_ENV; fi

  # Compose names the stack after this directory, and existing stacks pin container_name,
  # so it must match wherever the project already runs.
  REMOTE_DIR=$(mq ".environments.\"$KIT_ENV\".dir // \"\"")
  if [[ -z $REMOTE_DIR && $KIT_ENV == prod ]]; then REMOTE_DIR=$(mq '.deploy.dir // ""'); fi
  [[ -n $REMOTE_DIR ]] || REMOTE_DIR=apps/$APP
  REMOTE_DIR=${REMOTE_DIR%/}
  if [[ ! $REMOTE_DIR =~ ^/?[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ || /$REMOTE_DIR/ == */../* || /$REMOTE_DIR/ == */./* ]]; then
    error "server directory not allowed: '$REMOTE_DIR' (relative to the deploy user's home, or absolute)"
  fi

  MODE=$(mq '.mode // ""')
  [[ $MODE == shared || $MODE == solo ]] || error "mode must be 'shared' or 'solo' (got '$MODE')"

  COMPOSE_FILE=$(mq '.compose // "docker-compose.prod.yml"')
  [[ $COMPOSE_FILE =~ ^[A-Za-z0-9._-]+$ ]] \
    || error "compose must be a file name in the project root (got '$COMPOSE_FILE')"

  WAIT_TIMEOUT=$(mq '.deploy.wait_timeout // 120')
  [[ $WAIT_TIMEOUT =~ ^[1-9][0-9]*$ ]] || error "deploy.wait_timeout must be a positive integer"

  SECRETS_REL=deploy/secrets.$KIT_ENV.sops.yaml
  SECRETS_FILE=$PROJECT_DIR/$SECRETS_REL

  local path
  mapfile -t TEMPLATES < <(mq '.templates // [] | .[]')
  for path in "${TEMPLATES[@]}"; do
    is_safe_relpath "$path" || { error "template path not allowed: '$path'"; continue; }
    [[ $path == *.tmpl ]] || error "template must end in .tmpl: $path"
    [[ -f $PROJECT_DIR/$path ]] || error "template not found: $path"
  done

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

  declare -gA SECRET_KIND=()
  local name generate required optional
  while IFS='|' read -r name generate required optional; do
    [[ -n $name ]] || continue
    if [[ ! $name =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
      error "secret name must be UPPER_SNAKE_CASE: $name"; continue
    fi
    [[ $name != KIT_* ]] || { error "secret names starting with KIT_ are reserved: $name"; continue; }
    local kinds=0
    [[ -n $generate ]] && kinds=$((kinds + 1))
    [[ $required == true ]] && kinds=$((kinds + 1))
    [[ $optional == true ]] && kinds=$((kinds + 1))
    if ((kinds != 1)); then
      error "secret $name: needs exactly one of 'generate: <kind>', 'required: true', 'optional: true'"
    elif [[ -n $generate ]]; then
      case $generate in
        hex32 | hex64 | base64-32) SECRET_KIND[$name]=generate:$generate ;;
        *) error "secret $name: unknown generate kind '$generate' (hex32, hex64, base64-32)" ;;
      esac
    elif [[ $required == true ]]; then
      SECRET_KIND[$name]=required
    else
      SECRET_KIND[$name]=optional
    fi
  done < <(mq '.secrets // {} | to_entries | .[] | .key + "|" + (.value.generate // "") + "|" + ((.value.required // false) | tostring) + "|" + ((.value.optional // false) | tostring)')

  TARGET_HOST=${VPS_HOST:-$(mq ".environments.\"$KIT_ENV\".host // \"\"")}
  TARGET_USER=${VPS_USER:-$(mq ".environments.\"$KIT_ENV\".user // \"\"")}
  TARGET_PORT=${VPS_PORT:-$(mq ".environments.\"$KIT_ENV\".port // 22")}
}

require_valid_manifest() {
  load_manifest
  if ((${#ERRORS[@]})); then
    local e
    for e in "${ERRORS[@]}"; do err "$e"; done
    die "$MANIFEST_REL has ${#ERRORS[@]} problem(s)"
  fi
}
