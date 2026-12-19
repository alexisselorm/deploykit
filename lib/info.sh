# shellcheck shell=bash

# Read-only project summary for people and for the TUI. Never connects and never decrypts.
cmd_info() {
  local json=0
  while (($#)); do
    case $1 in
      --json) json=1; shift ;;
      *) die "unknown option for info: $1" ;;
    esac
  done
  ((json)) && need_json

  MANIFEST=$PROJECT_DIR/$MANIFEST_REL
  [[ -f $MANIFEST ]] || die "$PROJECT_DIR is not set up for deploykit yet: no $MANIFEST_REL (run: kit init --server own|shared --recipient <age key>)"
  yq '.' "$MANIFEST" >/dev/null 2>&1 || die "$MANIFEST_REL is not valid YAML"
  local version
  version=$(mq '.version // ""')
  [[ $version == 2 ]] || die "$MANIFEST_REL: version '$version' is not supported by deploykit $KIT_VERSION (expects 2)"

  PROJECT=$(mq '.project // ""')
  COMPOSE_FILE=$(mq '.compose // "docker-compose.prod.yml"')
  TRAEFIK=$(mq '.traefik // "external"')
  WAIT_TIMEOUT=$(mq '.deploy.wait_timeout // 120')
  discover_env_files

  local -a env_names=()
  local name
  while IFS= read -r name; do [[ -n $name ]] && env_names+=("$name"); done < <(mq '.environments // {} | keys | .[]')

  local -a env_parts=()
  local server dir host user port host_src user_src port_src
  local cur_server="" cur_dir="" cur_host="" cur_user="" cur_port=""
  local cur_host_src="" cur_user_src="" cur_port_src=""
  for name in "${env_names[@]}"; do
    server=$(mq ".environments.\"$name\".server // \"\"")
    dir=$(mq ".environments.\"$name\".dir // \"\"")
    if [[ -z $dir ]]; then
      if [[ $name == prod ]]; then dir=apps/$PROJECT; else dir=apps/$PROJECT-$name; fi
    fi
    dir=${dir%/}

    host=$(mq ".environments.\"$name\".host // \"\"")
    if [[ -n $host ]]; then
      host_src=manifest
    elif [[ -n ${VPS_HOST:-} ]]; then
      host=$VPS_HOST host_src=VPS_HOST
    else
      host="" host_src=default
    fi

    user=$(mq ".environments.\"$name\".user // \"\"")
    if [[ -n $user ]]; then
      user_src=manifest
    elif [[ -n ${VPS_USER:-} ]]; then
      user=$VPS_USER user_src=VPS_USER
    elif [[ -n ${VPS_USERNAME:-} ]]; then
      user=$VPS_USERNAME user_src=VPS_USERNAME
    else
      user="" user_src=default
    fi

    port=$(mq ".environments.\"$name\".port // \"\"")
    if [[ -n $port ]]; then
      port_src=manifest
    elif [[ -n ${VPS_PORT:-} ]]; then
      port=$VPS_PORT port_src=VPS_PORT
    else
      port=22 port_src=default
    fi

    if [[ $name == "$KIT_ENV" ]]; then
      cur_server=$server cur_dir=$dir cur_host=$host cur_user=$user cur_port=$port
      cur_host_src=$host_src cur_user_src=$user_src cur_port_src=$port_src
    fi

    if ((json)); then
      local port_json=null
      [[ $port =~ ^[0-9]+$ ]] && port_json=$port
      env_parts+=("$(jq -n \
        --arg name "$name" --arg server "$server" --arg dir "$dir" \
        --arg host "$host" --arg user "$user" --argjson port "$port_json" \
        --arg host_src "$host_src" --arg user_src "$user_src" --arg port_src "$port_src" \
        '{name: $name, server: $server, dir: $dir, host: $host, user: $user, port: $port,
          sources: {host: $host_src, user: $user_src, port: $port_src}}')")
    fi
  done

  local compose=$PROJECT_DIR/$COMPOSE_FILE
  local -a services=()
  if [[ -f $compose ]]; then
    while IFS= read -r name; do [[ -n $name ]] && services+=("$name"); done < <(yq '.services // {} | keys | .[]' "$compose" 2>/dev/null || true)
  fi

  if ((json)); then
    local manifest_json envs_json services_json current_json
    manifest_json=$(yq -o=json '.' "$MANIFEST")
    if ((${#env_parts[@]})); then
      envs_json=$(printf '%s\n' "${env_parts[@]}" | jq -s -c .)
    else
      envs_json='[]'
    fi
    services_json=$(json_array "${services[@]}")
    if [[ " ${env_names[*]} " == *" $KIT_ENV "* ]]; then
      current_json=$(jq -n --arg e "$KIT_ENV" '$e')
    else
      current_json=null
    fi
    jq -n \
      --argjson m "$manifest_json" \
      --argjson envs "$envs_json" \
      --argjson services "$services_json" \
      --argjson env_files "$(json_array "${ENV_FILES[@]}")" \
      --argjson current "$current_json" \
      --arg kit "$KIT_VERSION" \
      --argjson schema "$SCHEMA_VERSION" \
      '{schema_version: $schema, kit_version: $kit,
        project: ($m.project // ""),
        compose: ($m.compose // "docker-compose.prod.yml"),
        traefik: ($m.traefik // "external"),
        wait_timeout: ($m.deploy.wait_timeout // 120),
        services: $services,
        protected: ($m.protected // []),
        migrate: ($m.migrate // []),
        match: ($m.match // []),
        allow_missing: ($m.allow_missing // []),
        files: ($m.files // []),
        env_files: $env_files,
        environment: $current,
        environments: $envs}'
    return
  fi

  printf 'project:  %s (%s, traefik %s)\n' "$PROJECT" "$COMPOSE_FILE" "$TRAEFIK"
  if [[ " ${env_names[*]} " == *" $KIT_ENV "* ]]; then
    printf 'env:      %s (%s server, %s) %s@%s:%s\n' "$KIT_ENV" "$cur_server" "$cur_dir" \
      "$cur_user" "$cur_host" "$cur_port"
  else
    printf 'env:      %s is not in %s (available: %s)\n' "$KIT_ENV" "$MANIFEST_REL" "${env_names[*]:-none}"
  fi
  printf 'services: %s\n' "${services[*]:-none}"
  printf 'env files: %s\n' "${ENV_FILES[*]}"
  if ((${#env_names[@]} > 1)); then printf 'environments: %s\n' "${env_names[*]}"; fi
}
