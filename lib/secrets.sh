# shellcheck shell=bash

template_vars() {
  grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' "$1" | sed 's/^\${//; s/}$//' | sort -u || true
}

unsupported_expressions() {
  grep -oE '\$\{[^}]*\}?' "$1" | grep -vE '^\$\{[A-Za-z_][A-Za-z0-9_]*\}$' | sort -u || true
}

# Keys are stored in plaintext by sops, so presence can be checked without the decryption key.
stored_secret_keys() {
  yq 'del(.sops) | keys | .[]' "$SECRETS_FILE"
}

declare -gA SECRET_VALUE=()
decrypt_secrets() {
  need sops jq
  local json key value
  json=$(sops decrypt --output-type json "$SECRETS_FILE") || die "could not decrypt $SECRETS_REL (is SOPS_AGE_KEY or SOPS_AGE_KEY_FILE set?)"
  while IFS= read -r -d '' key && IFS= read -r -d '' value; do
    SECRET_VALUE[$key]=$value
  done < <(jq -j 'to_entries[] | .key, "\u0000", (.value | if type == "string" then . else tojson end), "\u0000"' <<<"$json")
}

is_builtin() {
  local b
  for b in "${BUILTIN_VARS[@]}"; do [[ $1 == "$b" ]] && return 0; done
  return 1
}

check_templates() {
  local tmpl var expr
  declare -gA USED_VARS=()
  for tmpl in "${TEMPLATES[@]}"; do
    [[ -f $PROJECT_DIR/$tmpl ]] || continue
    while IFS= read -r expr; do
      [[ -n $expr ]] && error "$tmpl: unsupported expression $expr (only \${NAME} is substituted)"
    done < <(unsupported_expressions "$PROJECT_DIR/$tmpl")
    if grep -qE "=[[:space:]]*['\"].*\\\$\{" "$PROJECT_DIR/$tmpl"; then
      error "$tmpl: placeholders must not be inside quotes (the kit escapes values for unquoted use)"
    fi
    while IFS= read -r var; do
      [[ -n $var ]] || continue
      USED_VARS[$var]=1
      is_builtin "$var" || [[ -v SECRET_KIND[$var] ]] \
        || error "$tmpl: \${$var} is not declared under 'secrets' in $MANIFEST_REL"
    done < <(template_vars "$PROJECT_DIR/$tmpl")
  done
  for var in "${!SECRET_KIND[@]}"; do
    [[ -v USED_VARS[$var] ]] || warn "secret $var is declared but no template uses it"
  done
}

check_secret_presence() {
  if [[ ! -f $SECRETS_FILE ]]; then
    error "$SECRETS_REL does not exist (run: kit secrets init --env $KIT_ENV --recipient <age key>)"
    return
  fi
  declare -A stored=()
  local key
  while IFS= read -r key; do [[ -n $key ]] && stored[$key]=1; done < <(stored_secret_keys)
  for key in "${!SECRET_KIND[@]}"; do
    [[ -v stored[$key] || ${SECRET_KIND[$key]} == optional ]] && continue
    if [[ ${SECRET_KIND[$key]} == required ]]; then
      error "$SECRETS_REL: $key is missing (run: kit secrets set $key --env $KIT_ENV)"
    else
      error "$SECRETS_REL: $key is missing (run: kit secrets fill --env $KIT_ENV, then commit)"
    fi
  done
  for key in "${!stored[@]}"; do
    [[ -v SECRET_KIND[$key] ]] || warn "$SECRETS_REL: $key is stored but not declared in $MANIFEST_REL"
  done
}

check_compose() {
  local compose=$PROJECT_DIR/$COMPOSE_FILE
  if [[ ! -f $compose ]]; then
    error "compose file not found: $COMPOSE_FILE"
    return
  fi
  yq '.' "$compose" >/dev/null 2>&1 || { error "$COMPOSE_FILE is not valid YAML"; return; }

  local service
  for service in "${MIGRATE_SERVICES[@]}"; do
    [[ $(yq ".services | has(\"$service\")" "$compose") == true ]] \
      || error "migrate service '$service' is not defined in $COMPOSE_FILE"
  done

  local external has_traefik
  external=$(yq '.networks."traefik-public".external // false' "$compose")
  has_traefik=$(yq '[.services[] | select((.image // "") | test("^traefik(:|$)"))] | length > 0' "$compose")
  if [[ $MODE == shared ]]; then
    [[ $external == true ]] || error "mode shared: $COMPOSE_FILE must declare networks.traefik-public with external: true"
    [[ $has_traefik == false ]] || error "mode shared: $COMPOSE_FILE must not run its own Traefik"
  elif [[ $MODE == solo ]]; then
    [[ $external == false ]] || error "mode solo: $COMPOSE_FILE must not depend on an external traefik-public network"
    [[ $has_traefik == true ]] || warn "mode solo: no Traefik service found in $COMPOSE_FILE"
  fi
}

check_gitignore() {
  git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  git -C "$PROJECT_DIR" check-ignore -q .kit/render \
    || warn ".kit/ is not gitignored; rendered secrets could be committed"
  local tmpl rendered
  for tmpl in "${TEMPLATES[@]}"; do
    rendered=${tmpl%.tmpl}
    if git -C "$PROJECT_DIR" ls-files --error-unmatch -- "$rendered" >/dev/null 2>&1; then
      error "$rendered is tracked by git but is rendered from $tmpl and may hold secrets"
    fi
  done
}

run_check() {
  load_manifest
  check_templates
  check_secret_presence
  check_compose
  check_gitignore
  if ((${#ERRORS[@]})); then
    local e
    for e in "${ERRORS[@]}"; do err "$e"; done
    return 1
  fi
  ok "$PROJECT ($KIT_ENV): manifest, templates, secrets and compose file are consistent"
}

# Compose parses env files itself: unquoted values interpolate $ (escaped as $$),
# " #" starts a comment, and surrounding whitespace or a leading quote changes parsing.
env_value_problem() {
  local value=$1
  if [[ $value == *$'\n'* || $value == *$'\r'* ]]; then echo "contains a line break"
  elif [[ $value =~ ^[[:space:]] || $value =~ [[:space:]]$ ]]; then echo "has leading or trailing whitespace"
  elif [[ $value == [\'\"]* ]]; then echo "starts with a quote"
  elif [[ $value =~ [[:space:]]# ]]; then echo "contains whitespace followed by #"
  fi
}

# Single pass, so a value that itself contains ${...} is never expanded again.
substitute() {
  local rest=$1 out="" placeholder var value
  while [[ $rest =~ \$\{([A-Za-z_][A-Za-z0-9_]*)\} ]]; do
    placeholder=${BASH_REMATCH[0]} var=${BASH_REMATCH[1]}
    if is_builtin "$var"; then value=${!var}; else value=${SECRET_VALUE[$var]:-}; fi
    out+=${rest%%"$placeholder"*}${value//\$/\$\$}
    rest=${rest#*"$placeholder"}
  done
  printf '%s%s\n' "$out" "$rest"
}

# Stage layout mirrors the app directory on the server.
render_stage() {
  local out=$1
  decrypt_secrets

  local key kind problem problems=0
  for key in "${!SECRET_KIND[@]}"; do
    kind=${SECRET_KIND[$key]}
    if [[ -z ${SECRET_VALUE[$key]:-} && $kind == optional ]]; then
      continue
    elif [[ -z ${SECRET_VALUE[$key]:-} ]]; then
      if [[ $kind == required ]]; then
        err "$key is empty or missing in $SECRETS_REL"
      else
        err "$key is empty or missing in $SECRETS_REL (run: kit secrets fill --env $KIT_ENV)"
      fi
      problems=1
    else
      problem=$(env_value_problem "${SECRET_VALUE[$key]}")
      if [[ -n $problem ]]; then
        err "$key $problem, which compose env files cannot hold"
        problems=1
      fi
    fi
  done
  ((problems == 0)) || die "cannot render $KIT_ENV"

  # shellcheck disable=SC2034
  local KIT_PROJECT=$PROJECT KIT_APP=$APP
  local tmpl path
  (
    umask 077
    mkdir -p "$out/.kit"
    for tmpl in "${TEMPLATES[@]}"; do
      path=$out/${tmpl%.tmpl}
      mkdir -p "$(dirname "$path")"
      substitute "$(<"$PROJECT_DIR/$tmpl")" >"$path"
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
      printf 'KIT_MODE=%q\n' "$MODE"
      printf 'KIT_COMPOSE_FILE=%q\n' "$COMPOSE_FILE"
      printf 'KIT_WAIT_TIMEOUT=%q\n' "$WAIT_TIMEOUT"
      printf 'KIT_IMAGE_NS=%q\n' "deploykit/$APP"
    } >"$out/.kit/plan.env"
    local i
    : >"$out/.kit/migrations"
    for i in "${!MIGRATE_SERVICES[@]}"; do
      printf '%s\t%s\n' "${MIGRATE_SERVICES[$i]}" "${MIGRATE_COMMANDS[$i]}" >>"$out/.kit/migrations"
    done
  )
}

set_secret() {
  local key=$1 value=$2 problem
  problem=$(env_value_problem "$value")
  [[ -z $problem ]] || die "$key $problem, which compose env files cannot hold"
  jq -Rn --arg v "$value" '$v' | sops set --value-stdin "$SECRETS_FILE" "[\"$key\"]" \
    || die "could not write $key to $SECRETS_REL"
}

cmd_secrets_init() {
  local recipients=()
  while (($#)); do
    case $1 in
      --recipient) [[ -n ${2:-} ]] || die "--recipient needs a value"; recipients+=("$2"); shift 2 ;;
      *) die "unknown option for secrets init: $1" ;;
    esac
  done
  ((${#recipients[@]})) || die "at least one --recipient <age public key> is required"
  local r
  for r in "${recipients[@]}"; do
    [[ $r =~ ^age1[0-9a-z]+$ ]] || die "not an age public key: $r"
  done
  need sops

  local sops_config=$PROJECT_DIR/.sops.yaml
  local path_regex="^deploy/secrets\\.$KIT_ENV\\.sops\\.yaml\$"
  local joined
  joined=$(IFS=,; echo "${recipients[*]}")
  [[ -f $sops_config ]] || printf 'creation_rules: []\n' >"$sops_config"
  if [[ $(REGEX=$path_regex yq '[.creation_rules[] | select(.path_regex == strenv(REGEX))] | length' "$sops_config") != 0 ]]; then
    info ".sops.yaml already has a rule for $KIT_ENV; leaving it unchanged"
  else
    REGEX=$path_regex AGE=$joined yq -i '.creation_rules += [{"path_regex": strenv(REGEX), "age": strenv(AGE)}]' "$sops_config"
    ok "added $KIT_ENV rule to .sops.yaml"
  fi

  if [[ -f $SECRETS_FILE ]]; then
    info "$SECRETS_REL already exists"
  else
    mkdir -p "$(dirname "$SECRETS_FILE")"
    if ! (cd "$PROJECT_DIR" && printf '{}\n' | sops encrypt --filename-override "$SECRETS_REL" \
      --input-type yaml --output-type yaml /dev/stdin >"$SECRETS_REL.tmp"); then
      rm -f "$SECRETS_FILE.tmp"
      die "could not create $SECRETS_REL"
    fi
    mv "$SECRETS_FILE.tmp" "$SECRETS_FILE"
    ok "created $SECRETS_REL"
  fi
}

cmd_secrets_set() {
  local key=${1:-}
  [[ -n $key ]] || die "usage: kit secrets set KEY [--env ENV]  (value is read from stdin)"
  require_valid_manifest
  [[ -v SECRET_KIND[$key] ]] || die "$key is not declared under 'secrets' in $MANIFEST_REL"
  [[ -f $SECRETS_FILE ]] || die "$SECRETS_REL does not exist (run: kit secrets init)"
  local value
  if [[ -t 0 ]]; then
    IFS= read -rsp "$key ($KIT_ENV): " value
    echo >&2
  else
    value=$(cat)
  fi
  [[ -n $value || ${SECRET_KIND[$key]} == optional ]] || die "empty value; nothing written"
  set_secret "$key" "$value"
  ok "set $key in $SECRETS_REL"
}

cmd_secrets_fill() {
  require_valid_manifest
  [[ -f $SECRETS_FILE ]] || die "$SECRETS_REL does not exist (run: kit secrets init)"
  decrypt_secrets
  local key filled=0
  for key in "${!SECRET_KIND[@]}"; do
    [[ ${SECRET_KIND[$key]} == generate:* && -z ${SECRET_VALUE[$key]:-} ]] || continue
    set_secret "$key" "$(random_secret "${SECRET_KIND[$key]#generate:}")"
    ok "generated $key"
    filled=1
  done
  ((filled)) || info "no generated secrets were missing"
}

cmd_secrets_list() {
  require_valid_manifest
  [[ -f $SECRETS_FILE ]] || die "$SECRETS_REL does not exist (run: kit secrets init)"
  declare -A stored=()
  local key
  while IFS= read -r key; do [[ -n $key ]] && stored[$key]=1; done < <(stored_secret_keys)
  for key in $(printf '%s\n' "${!SECRET_KIND[@]}" "${!stored[@]}" | sort -u); do
    if [[ ! -v SECRET_KIND[$key] ]]; then
      printf '%-32s %-18s %s\n' "$key" "undeclared" "stored"
    else
      local state=MISSING
      if [[ -v stored[$key] ]]; then state=stored; elif [[ ${SECRET_KIND[$key]} == optional ]]; then state=unset; fi
      printf '%-32s %-18s %s\n' "$key" "${SECRET_KIND[$key]}" "$state"
    fi
  done
}

cmd_secrets_edit() {
  require_valid_manifest
  need sops
  [[ -f $SECRETS_FILE ]] || die "$SECRETS_REL does not exist (run: kit secrets init)"
  sops edit "$SECRETS_FILE"
}

# Reads a value the way compose's env_file parser does, so what lands in the secrets file is
# what the container actually saw.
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
  local unescaped=${raw//\$\$/}
  [[ $unescaped != *\$* ]] || DOTENV_NOTE="contains a bare \$ that compose was interpolating; check the value"
  DOTENV_VALUE=${raw//\$\$/\$}
}

cmd_secrets_import() {
  local file="" renames=()
  while (($#)); do
    case $1 in
      --rename) [[ ${2:-} =~ ^[A-Za-z_][A-Za-z0-9_]*=[A-Z_][A-Z0-9_]*$ ]] || die "--rename needs FROM=TO"; renames+=("$2"); shift 2 ;;
      -*) die "unknown option for secrets import: $1" ;;
      *) [[ -z $file ]] || die "import takes one file"; file=$1; shift ;;
    esac
  done
  [[ -n $file ]] || die "usage: kit secrets import ENV_FILE [--rename FROM=TO]... [--env ENV]"
  [[ -f $file ]] || die "no such file: $file"
  require_valid_manifest
  [[ -f $SECRETS_FILE ]] || die "$SECRETS_REL does not exist (run: kit secrets init)"
  decrypt_secrets

  declare -A rename_to=() incoming=()
  local r
  for r in "${renames[@]}"; do rename_to[${r%%=*}]=${r#*=}; done

  local line target skipped=() problems=0
  while IFS= read -r line || [[ -n $line ]]; do
    parse_dotenv_line "$line" || continue
    target=${rename_to[$DOTENV_KEY]:-$DOTENV_KEY}
    if [[ ! -v SECRET_KIND[$target] ]]; then
      skipped+=("$DOTENV_KEY")
      continue
    fi
    if [[ $DOTENV_NOTE == unterminated* ]]; then
      err "$DOTENV_KEY: $DOTENV_NOTE"; problems=1; continue
    fi
    [[ -z $DOTENV_NOTE ]] || warn "$DOTENV_KEY: $DOTENV_NOTE"
    if [[ -v incoming[$target] && ${incoming[$target]} != "$DOTENV_VALUE" ]]; then
      err "$target appears twice in $file with different values"; problems=1; continue
    fi
    if [[ -z $DOTENV_VALUE && ${SECRET_KIND[$target]} != optional ]]; then
      warn "$DOTENV_KEY is empty in $file; not imported ($target is ${SECRET_KIND[$target]})"
      continue
    fi
    local problem
    problem=$(env_value_problem "$DOTENV_VALUE")
    if [[ -n $problem ]]; then
      err "$DOTENV_KEY $problem, which compose env files cannot hold"; problems=1; continue
    fi
    incoming[$target]=$DOTENV_VALUE
  done <"$file"
  ((problems == 0)) || die "nothing imported; fix the problems above"

  local key label
  for key in $(printf '%s\n' "${!incoming[@]}" | sort); do
    if [[ -v SECRET_VALUE[$key] && ${SECRET_VALUE[$key]} == "${incoming[$key]}" ]]; then
      info "$key unchanged"
      continue
    fi
    label=set
    [[ -v SECRET_VALUE[$key] ]] && label=replaced
    set_secret "$key" "${incoming[$key]}"
    ok "$key $label"
  done
  if ((${#skipped[@]})); then
    info "not declared in $MANIFEST_REL, so not imported: ${skipped[*]}"
  fi
}
