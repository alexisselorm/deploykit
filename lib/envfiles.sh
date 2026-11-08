# shellcheck shell=bash

# Each env file the server reads is stored as deploy/<env>/<path>.sops: the same dotenv text,
# values encrypted, keys readable. What is deployed is byte-for-byte what was encrypted, so
# compose parses it exactly as it parses the file on the server today.

sops_decrypt() { sops decrypt --input-type dotenv --output-type dotenv "$1"; }

encrypt_stdin_to() {
  local rel=$1 tmp
  mkdir -p "$(dirname "$PROJECT_DIR/$rel")"
  # mktemp creates a new file, so a committed symlink at a fixed .tmp name cannot redirect the write.
  tmp=$(mktemp "$PROJECT_DIR/$rel.XXXXXX")
  if (cd "$PROJECT_DIR" && sops encrypt --filename-override "$rel" --input-type dotenv \
    --output-type dotenv /dev/stdin >"$tmp"); then
    mv "$tmp" "$PROJECT_DIR/$rel"
  else
    rm -f "$tmp"
    return 1
  fi
}

# sops keeps keys in plaintext, so these work without the decryption key.
encrypted_keys() {
  grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "$1" | sed 's/=$//' | grep -v '^sops_' || true
}

dotenv_keys() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    parse_dotenv_line "$line" && printf '%s\n' "$DOTENV_KEY"
  done <"$1"
}

is_allowed_missing() {
  local entry
  for entry in "${ALLOW_MISSING[@]}"; do [[ $entry == "$1" ]] && return 0; done
  return 1
}

# Reads a value the way compose's env_file parser does.
DOTENV_KEY="" DOTENV_VALUE="" DOTENV_NOTE=""
parse_dotenv_line() {
  local line=$1 raw
  DOTENV_KEY="" DOTENV_VALUE="" DOTENV_NOTE=""
  line=${line%$'\r'}
  [[ $line =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$ ]] || return 1
  DOTENV_KEY=${BASH_REMATCH[2]}
  raw=${BASH_REMATCH[3]}
  raw=${raw#"${raw%%[![:space:]]*}"}
  if [[ $raw == \'* ]]; then
    [[ $raw =~ ^\'([^\']*)\' ]] || { DOTENV_NOTE="unterminated single quote"; return 0; }
    DOTENV_VALUE=${BASH_REMATCH[1]}
    return 0
  fi
  if [[ $raw == \"* ]]; then
    [[ $raw =~ ^\"(([^\"\\]|\\.)*)\" ]] || { DOTENV_NOTE="unterminated double quote"; return 0; }
    raw=${BASH_REMATCH[1]}
    raw=${raw//\\\"/\"}
    raw=${raw//\\\\/\\}
  elif [[ $raw =~ ^(.*[^[:space:]])?[[:space:]]+#.*$ ]]; then
    raw=${BASH_REMATCH[1]}
  elif [[ $raw == \#* ]]; then
    raw=""
  fi
  raw=${raw%"${raw##*[![:space:]]}"}
  DOTENV_VALUE=${raw//\$\$/\$}
}

declare -gA PARSED=()
parse_into_parsed() {
  PARSED=()
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    parse_dotenv_line "$line" && PARSED[$DOTENV_KEY]=$DOTENV_VALUE
  done
}

env_value_problem() {
  local value=$1
  if [[ $value == *$'\n'* || $value == *$'\r'* ]]; then echo "contains a line break"
  elif [[ $value =~ ^[[:space:]] || $value =~ [[:space:]]$ ]]; then echo "has leading or trailing whitespace"
  elif [[ $value == [\'\"]* ]]; then echo "starts with a quote"
  elif [[ $value =~ [[:space:]]# ]]; then echo "contains whitespace followed by #"
  fi
}

check_env_files() {
  local path enc example key
  for path in "${ENV_FILES[@]}"; do
    enc=$(encrypted_path "$path")
    example=$PROJECT_DIR/$path.example
    if is_unset_optional "$path"; then
      info "$path is optional and not set for $KIT_ENV"
      continue
    fi
    if [[ ! -f $PROJECT_DIR/$enc ]]; then
      error "$enc is missing: $KIT_ENV has no $path (run: kit env pull --env $KIT_ENV, or kit env edit $path --env $KIT_ENV)"
      continue
    fi
    if [[ ! -f $example ]]; then
      warn "$path.example does not exist, so $KIT_ENV's $path cannot be checked for missing variables"
      continue
    fi
    declare -A have=() want=()
    while IFS= read -r key; do [[ -n $key ]] && have[$key]=1; done < <(encrypted_keys "$PROJECT_DIR/$enc")
    while IFS= read -r key; do [[ -n $key ]] && want[$key]=1; done < <(dotenv_keys "$example")
    for key in "${!want[@]}"; do
      [[ -v have[$key] ]] && continue
      is_allowed_missing "$path:$key" && continue
      error "$key is in $path.example but not in $KIT_ENV's $path (run: kit env set $path $key --env $KIT_ENV, or list '$path:$key' under allow_missing)"
    done
    for key in "${!have[@]}"; do
      [[ -v want[$key] ]] || warn "$KIT_ENV's $path sets $key, which $path.example does not document"
    done
    unset have want
  done

  local group member file key
  for group in "${MATCH_GROUPS[@]}"; do
    for member in $group; do
      file=${member%%:*} key=${member#*:}
      if ! is_managed_env_file "$file"; then
        error "match: $file is not an env file this stack reads"
      elif [[ -f $PROJECT_DIR/$(encrypted_path "$file") ]] \
        && ! encrypted_keys "$PROJECT_DIR/$(encrypted_path "$file")" | grep -qx "$key"; then
        error "match: $KIT_ENV's $file has no $key"
      fi
    done
  done
}

check_compose() {
  local compose=$PROJECT_DIR/$COMPOSE_FILE
  if [[ ! -f $compose ]]; then
    error "compose file not found: $COMPOSE_FILE"
    return
  fi
  yq '.' "$compose" >/dev/null 2>&1 || { error "$COMPOSE_FILE is not valid YAML"; return; }

  local service siblings
  for service in "${MIGRATE_SERVICES[@]}"; do
    if [[ $(yq ".services | has(\"$service\")" "$compose") != true ]]; then
      error "migrate service '$service' is not defined in $COMPOSE_FILE"
      continue
    fi
    # `compose run` would ask for the same fixed address as the running container.
    if [[ $(yq "[.services.\"$service\".networks // {} | select(tag == \"!!map\") | .[] | select(tag == \"!!map\") | select(has(\"ipv4_address\") or has(\"ipv6_address\"))] | length" "$compose") != 0 ]]; then
      siblings=$(yq ".services.\"$service\".image as \$img | .services | to_entries | .[] | select(.value.image == \$img and .key != \"$service\" and ((.value.networks // {} | tostring) | test(\"ipv[46]_address\") | not)) | .key" "$compose" \
        | while IFS= read -r sibling; do is_protected_service "$sibling" || echo "$sibling"; done | paste -sd, -)
      if [[ -n $siblings ]]; then
        error "migrate service '$service' has a fixed IP address, so a one-off migration container cannot start (use a service with the same image: $siblings)"
      else
        error "migrate service '$service' has a fixed IP address, so a one-off migration container cannot start, and every other service with its image is protected or has a fixed address too"
      fi
    fi
    if is_protected_service "$service"; then
      error "migrate service '$service' is protected; migrations would start a second copy of it"
    fi
  done
  for service in "${PROTECTED[@]}"; do
    [[ $(yq ".services | has(\"$service\")" "$compose") == true ]] \
      || error "protected service '$service' is not defined in $COMPOSE_FILE"
  done

  local external has_traefik
  external=$(yq '.networks."traefik-public".external // false' "$compose")
  has_traefik=$(yq '[.services[] | select((.image // "") | test("^traefik(:|$)"))] | length > 0' "$compose")
  if [[ $TRAEFIK == external ]]; then
    [[ $external == true ]] || error "traefik: external needs networks.traefik-public with external: true in $COMPOSE_FILE"
    [[ $has_traefik == false ]] || error "traefik: external, but $COMPOSE_FILE runs its own Traefik (set traefik: bundled)"
  else
    [[ $has_traefik == true ]] || error "traefik: bundled, but $COMPOSE_FILE has no Traefik service"
  fi
}

check_gitignore() {
  git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  local path enc
  for path in "${ENV_FILES[@]}"; do
    enc=$(encrypted_path "$path")
    if [[ -f $PROJECT_DIR/$enc ]] && git -C "$PROJECT_DIR" check-ignore -q -- "$enc"; then
      error "$enc is gitignored, so it would never be committed (add '!deploy/**' to .gitignore)"
    fi
    if git -C "$PROJECT_DIR" ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then
      error "$path is tracked by git in plaintext"
    fi
  done
  git -C "$PROJECT_DIR" check-ignore -q .kit/render || warn ".kit/ is not gitignored; rendered env files could be committed"
}

is_protected_service() {
  local p
  for p in "${PROTECTED[@]}"; do [[ $p == "$1" ]] && return 0; done
  return 1
}

# CI runs the kit version named in the project's workflow, which may not be this one.
check_kit_versions() {
  local workflows=$PROJECT_DIR/.github/workflows refs ref major
  [[ -d $workflows ]] || return 0
  refs=$(grep -rhoE 'alexisselorm/deploykit/\.github/workflows/deploy\.yml@[A-Za-z0-9._-]+|kit-ref:[[:space:]]*[A-Za-z0-9._-]+' "$workflows" 2>/dev/null \
    | sed -E 's/.*@//; s/kit-ref:[[:space:]]*//' | sort -u)
  [[ -n $refs ]] || return 0
  major=v${KIT_VERSION%%.*}
  info "this machine runs deploykit $KIT_VERSION; CI runs $(paste -sd' ' <<<"$refs")"
  if (($(wc -l <<<"$refs") > 1)); then
    warn "the workflow's uses: ref and kit-ref differ; keep them equal"
  fi
  while IFS= read -r ref; do
    [[ $ref == "$major" || $ref == "v$KIT_VERSION" || $ref == "$major".* ]] \
      || warn "CI runs deploykit $ref but this machine runs $KIT_VERSION; they may behave differently"
    if ((${#PROTECTED[@]})) && [[ $ref =~ ^v([0-9]+)\.([0-9]+)(\.[0-9]+)?$ ]] \
      && ((BASH_REMATCH[1] < 2 || (BASH_REMATCH[1] == 2 && BASH_REMATCH[2] < 1))); then
      error "the manifest lists protected services, which CI's deploykit $ref ignores (needs 2.1.0 or later)"
    fi
  done <<<"$refs"
}

run_check() {
  load_manifest
  check_compose
  check_env_files
  check_gitignore
  check_kit_versions
  if ((${#ERRORS[@]})); then
    local e
    for e in "${ERRORS[@]}"; do err "$e"; done
    return 1
  fi
  ok "$PROJECT ($KIT_ENV): env files, compose file and manifest are consistent"
}

check_match_values() {
  local group member file key first="" first_member="" problems=0
  for group in "${MATCH_GROUPS[@]}"; do
    first="" first_member=""
    for member in $group; do
      file=${member%%:*} key=${member#*:}
      is_unset_optional "$file" && continue
      parse_into_parsed < <(sops_decrypt "$PROJECT_DIR/$(encrypted_path "$file")")
      if [[ -z $first_member ]]; then
        first=${PARSED[$key]:-} first_member=$member
      elif [[ ${PARSED[$key]:-} != "$first" ]]; then
        err "$member differs from $first_member (they are listed together under match)"
        problems=1
      fi
    done
  done
  return $problems
}

# Stage layout mirrors the app directory on the server.
render_stage() {
  local out=$1 path
  need sops
  check_match_values || die "cannot render $KIT_ENV"
  (
    umask 077
    mkdir -p "$out/.kit"
    for path in "${ENV_FILES[@]}"; do
      is_unset_optional "$path" && continue
      mkdir -p "$(dirname "$out/$path")"
      sops_decrypt "$PROJECT_DIR/$(encrypted_path "$path")" >"$out/$path" \
        || die "could not decrypt $(encrypted_path "$path") (is SOPS_AGE_KEY or SOPS_AGE_KEY_FILE set?)"
    done
    for path in "${EXTRA_FILES[@]}"; do
      mkdir -p "$(dirname "$out/$path")"
      cp "$PROJECT_DIR/$path" "$out/$path"
    done
    cp "$PROJECT_DIR/$COMPOSE_FILE" "$out/$COMPOSE_FILE"
    cp "$KIT_ROOT/remote/remote.sh" "$out/.kit/remote.sh"
    {
      printf 'KIT_APP=%q\n' "$APP"
      printf 'KIT_ENV=%q\n' "$KIT_ENV"
      printf 'KIT_TRAEFIK=%q\n' "$TRAEFIK"
      printf 'KIT_SERVER=%q\n' "$SERVER"
      printf 'KIT_COMPOSE_FILE=%q\n' "$COMPOSE_FILE"
      printf 'KIT_WAIT_TIMEOUT=%q\n' "$WAIT_TIMEOUT"
      printf 'KIT_IMAGE_NS=%q\n' "deploykit/$APP"
      printf 'KIT_PROTECTED=%q\n' "${PROTECTED[*]}"
    } >"$out/.kit/plan.env"
    local i
    : >"$out/.kit/migrations"
    for i in "${!MIGRATE_SERVICES[@]}"; do
      printf '%s\t%s\n' "${MIGRATE_SERVICES[$i]}" "${MIGRATE_COMMANDS[$i]}" >>"$out/.kit/migrations"
    done
  )
}

require_env_file_arg() {
  local path
  path=$(normalize_path "${1:-}")
  [[ -n $path ]] || die "name an env file, e.g. env/backend.env or .env"
  is_managed_env_file "$path" || die "$path is not an env file this stack reads (known: ${ENV_FILES[*]})"
  printf '%s' "$path"
}

cmd_env_pull() {
  local force=0
  while (($#)); do
    case $1 in
      --force) force=1; shift ;;
      *) die "unknown option for env pull: $1" ;;
    esac
  done
  require_valid_manifest
  require_target
  need sops
  local path enc remote pulled=0
  for path in "${ENV_FILES[@]}"; do
    enc=$(encrypted_path "$path")
    if [[ -f $PROJECT_DIR/$enc && $force == 0 ]]; then
      info "$enc exists; skipping (use --force to replace it with the server's copy)"
      continue
    fi
    remote=$(printf '%q' "$REMOTE_DIR/$path")
    if ! ssh_target "test -f $remote" </dev/null; then
      if is_optional_env_file "$path"; then info "$TARGET_HOST has no $REMOTE_DIR/$path (optional)"
      else warn "$TARGET_HOST has no $REMOTE_DIR/$path"
      fi
      continue
    fi
    ssh_target "cat $remote" </dev/null | encrypt_stdin_to "$enc" || die "could not pull $path"
    ok "pulled $REMOTE_DIR/$path into $enc"
    pulled=1
  done
  ((pulled)) && info "review with: kit check --env $KIT_ENV; then commit deploy/$KIT_ENV/"
  return 0
}

cmd_env_import() {
  local dir=${1:-}
  [[ -d $dir ]] || die "usage: kit env import DIR [--env ENV]  (DIR mirrors the server's app directory)"
  require_valid_manifest
  need sops
  local path enc imported=0
  for path in "${ENV_FILES[@]}"; do
    [[ -f $dir/$path ]] || { warn "$dir has no $path"; continue; }
    enc=$(encrypted_path "$path")
    encrypt_stdin_to "$enc" <"$dir/$path" || die "could not encrypt $path"
    ok "imported $path into $enc"
    imported=1
  done
  ((imported)) || die "nothing imported from $dir"
}

cmd_env_diff() {
  (($# == 0)) || die "env diff takes no arguments besides --env"
  require_valid_manifest
  require_target
  need sops
  local path enc remote key differences=0
  declare -A repo=()
  for path in "${ENV_FILES[@]}"; do
    enc=$(encrypted_path "$path")
    remote=$(printf '%q' "$REMOTE_DIR/$path")
    if [[ ! -f $PROJECT_DIR/$enc ]]; then
      if is_optional_env_file "$path" && ! ssh_target "test -f $remote" </dev/null; then continue; fi
      printf '%s: not in the repo\n' "$path"; differences=1; continue
    fi
    parse_into_parsed < <(sops_decrypt "$PROJECT_DIR/$enc")
    repo=()
    for key in "${!PARSED[@]}"; do repo[$key]=${PARSED[$key]}; done
    if ! ssh_target "test -f $remote" </dev/null; then
      printf '%s: not on the server\n' "$path"; differences=1; continue
    fi
    parse_into_parsed < <(ssh_target "cat $remote" </dev/null)
    for key in $(printf '%s\n' "${!repo[@]}" "${!PARSED[@]}" | sort -u); do
      if [[ ! -v PARSED[$key] ]]; then printf '%s: %s only in the repo\n' "$path" "$key"; differences=1
      elif [[ ! -v repo[$key] ]]; then printf '%s: %s only on the server\n' "$path" "$key"; differences=1
      elif [[ ${PARSED[$key]} != "${repo[$key]}" ]]; then printf '%s: %s differs\n' "$path" "$key"; differences=1
      fi
    done
  done
  if ((differences)); then return 1; fi
  ok "$KIT_ENV: repo and $TARGET_HOST:$REMOTE_DIR hold the same values"
}

cmd_env_set() {
  local path="" key="" generate=""
  while (($#)); do
    case $1 in
      --generate) generate=${2:-}; shift 2 || die "--generate needs a kind" ;;
      -*) die "unknown option for env set: $1" ;;
      *) if [[ -z $path ]]; then path=$1; elif [[ -z $key ]]; then key=$1; else die "too many arguments"; fi; shift ;;
    esac
  done
  [[ $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "usage: kit env set ENV_FILE KEY [--generate hex32|hex64|base64-32]  (value from stdin)"
  require_valid_manifest
  need sops jq
  path=$(require_env_file_arg "$path")

  local value
  if [[ -n $generate ]]; then
    value=$(random_secret "$generate")
  elif [[ -t 0 ]]; then
    IFS= read -rsp "$key ($KIT_ENV $path): " value
    echo >&2
  else
    value=$(cat)
  fi
  local problem
  problem=$(env_value_problem "$value")
  [[ -z $problem ]] || die "$key $problem, which compose env files cannot hold"

  local targets=("$path:$key") group member
  for group in "${MATCH_GROUPS[@]}"; do
    [[ " $group " == *" $path:$key "* ]] || continue
    for member in $group; do [[ $member == "$path:$key" ]] || targets+=("$member"); done
  done

  local file enc
  for member in "${targets[@]}"; do
    file=${member%%:*} key=${member#*:}
    enc=$(encrypted_path "$file")
    if is_unset_optional "$file"; then
      if [[ $file != "$path" ]]; then
        info "$file is optional and not set for $KIT_ENV; not setting its $key"
        continue
      fi
      printf '# %s for %s\n' "$file" "$KIT_ENV" | encrypt_stdin_to "$enc" || die "could not create $enc"
      info "created $enc for optional $file"
    fi
    [[ -f $PROJECT_DIR/$enc ]] || die "$enc does not exist (run: kit env pull or kit env edit $file)"
    # The value goes in on stdin: as a jq argument it would be readable in /proc by other users.
    printf '%s' "${value//\$/\$\$}" | jq -Rs . \
      | sops set --input-type dotenv --output-type dotenv --value-stdin "$PROJECT_DIR/$enc" "[\"$key\"]" \
      || die "could not set $key in $enc"
    ok "set $key in $KIT_ENV's $file"
  done
}

cmd_env_unset() {
  local path=${1:-} key=${2:-}
  (($# == 2)) && [[ $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "usage: kit env unset ENV_FILE KEY [--env ENV]"
  require_valid_manifest
  need sops
  path=$(require_env_file_arg "$path")

  local targets=("$path:$key") group member
  for group in "${MATCH_GROUPS[@]}"; do
    [[ " $group " == *" $path:$key "* ]] || continue
    for member in $group; do [[ $member == "$path:$key" ]] || targets+=("$member"); done
    warn "$path:$key is listed under match; unsetting every key in its group (remove the group from $MANIFEST_REL too)"
  done

  local file enc
  for member in "${targets[@]}"; do
    file=${member%%:*} key=${member#*:}
    enc=$(encrypted_path "$file")
    if is_unset_optional "$file"; then
      info "$file is optional and not set for $KIT_ENV"
      continue
    fi
    [[ -f $PROJECT_DIR/$enc ]] || die "$enc does not exist"
    if ! encrypted_keys "$PROJECT_DIR/$enc" | grep -qx "$key"; then
      info "$KIT_ENV's $file has no $key"
      continue
    fi
    sops unset --input-type dotenv --output-type dotenv "$PROJECT_DIR/$enc" "[\"$key\"]" \
      || die "could not unset $key in $enc"
    ok "removed $key from $KIT_ENV's $file"
  done
}

cmd_env_edit() {
  require_valid_manifest
  need sops
  local path enc
  path=$(require_env_file_arg "${1:-}")
  enc=$(encrypted_path "$path")
  if [[ ! -f $PROJECT_DIR/$enc ]]; then
    if [[ -f $PROJECT_DIR/$path.example ]]; then
      encrypt_stdin_to "$enc" <"$PROJECT_DIR/$path.example" || die "could not create $enc"
      info "created $enc from $path.example; replace every placeholder"
    else
      printf '# %s for %s\n' "$path" "$KIT_ENV" | encrypt_stdin_to "$enc" || die "could not create $enc"
    fi
  fi
  local status=0
  sops edit --input-type dotenv --output-type dotenv "$PROJECT_DIR/$enc" || status=$?
  # sops exits 200 when the file was saved unchanged.
  ((status == 0 || status == 200)) || return "$status"
}

cmd_env_list() {
  require_valid_manifest
  local path enc example key state
  for path in "${ENV_FILES[@]}"; do
    enc=$(encrypted_path "$path")
    example=$PROJECT_DIR/$path.example
    printf '%s\n' "$path"
    if is_unset_optional "$path"; then
      printf '  (optional, not set for %s)\n' "$KIT_ENV"
      continue
    fi
    if [[ ! -f $PROJECT_DIR/$enc ]]; then
      printf '  (no %s)\n' "$enc"
      continue
    fi
    declare -A have=() want=()
    while IFS= read -r key; do [[ -n $key ]] && have[$key]=1; done < <(encrypted_keys "$PROJECT_DIR/$enc")
    if [[ -f $example ]]; then
      while IFS= read -r key; do [[ -n $key ]] && want[$key]=1; done < <(dotenv_keys "$example")
    fi
    for key in $(printf '%s\n' "${!have[@]}" "${!want[@]}" | sort -u); do
      if [[ -v have[$key] && -v want[$key] ]]; then state=set
      elif [[ -v have[$key] ]]; then state="set, not in .example"
      elif is_allowed_missing "$path:$key"; then state="unset (allowed)"
      else state=MISSING
      fi
      printf '  %-36s %s\n' "$key" "$state"
    done
    unset have want
  done
}
