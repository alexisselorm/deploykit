# shellcheck shell=bash

cmd_init() {
  local server="" dir="" project="" recipients=()
  while (($#)); do
    case $1 in
      --server) server=${2:-}; shift 2 || die "--server needs own or shared" ;;
      --dir) dir=${2:-}; shift 2 || die "--dir needs a directory" ;;
      --project) project=${2:-}; shift 2 || die "--project needs a name" ;;
      --recipient) [[ -n ${2:-} ]] || die "--recipient needs a value"; recipients+=("$2"); shift 2 ;;
      *) die "unknown option for init: $1" ;;
    esac
  done
  [[ -z $server || $server == own || $server == shared ]] || die "--server must be own or shared"
  local r
  for r in "${recipients[@]}"; do [[ $r =~ ^age1[0-9a-z]+$ ]] || die "not an age public key: $r"; done
  [[ $KIT_ENV =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid environment name: $KIT_ENV"
  need sops

  MANIFEST=$PROJECT_DIR/$MANIFEST_REL
  if [[ ! -f $MANIFEST ]]; then
    [[ -n $server ]] || die "a new project needs --server own|shared"
    ((${#recipients[@]})) || die "a new project needs at least one --recipient <age public key>"
    local compose=$PROJECT_DIR/docker-compose.prod.yml
    [[ -f $compose ]] || die "no docker-compose.prod.yml in $PROJECT_DIR"
    if [[ -z $project ]]; then
      project=$(basename "$PROJECT_DIR" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/-/g; s/^[^a-z0-9]*//')
    fi
    local traefik=external
    [[ $(yq '[.services[] | select((.image // "") | test("^traefik(:|$)"))] | length > 0' "$compose") == true ]] && traefik=bundled
    mkdir -p "$(dirname "$MANIFEST")"
    PROJECT_NAME=$project TRAEFIK_KIND=$traefik yq -n '
      .version = 2 |
      .project = strenv(PROJECT_NAME) |
      .compose = "docker-compose.prod.yml" |
      .traefik = strenv(TRAEFIK_KIND) |
      .deploy.wait_timeout = 120 |
      .environments = {}' >"$MANIFEST"
    ok "created $MANIFEST_REL (project $project, traefik $traefik)"
  fi

  if [[ $(yq ".environments | has(\"$KIT_ENV\")" "$MANIFEST") != true ]]; then
    [[ -n $server ]] || die "environment $KIT_ENV is new; it needs --server own|shared"
    SERVER_KIND=$server yq -i ".environments.\"$KIT_ENV\".server = strenv(SERVER_KIND)" "$MANIFEST"
    ok "added environment $KIT_ENV ($server server)"
  elif [[ -n $server && $(yq ".environments.\"$KIT_ENV\".server" "$MANIFEST") != "$server" ]]; then
    SERVER_KIND=$server yq -i ".environments.\"$KIT_ENV\".server = strenv(SERVER_KIND)" "$MANIFEST"
    ok "environment $KIT_ENV now runs on a $server server"
  fi
  if [[ -n $dir ]]; then
    DIR=$dir yq -i ".environments.\"$KIT_ENV\".dir = strenv(DIR)" "$MANIFEST"
    ok "environment $KIT_ENV deploys to $dir"
  fi

  if ((${#recipients[@]})); then
    local sops_config=$PROJECT_DIR/.sops.yaml
    local path_regex="^deploy/$KIT_ENV/.*\\.sops\$"
    local joined
    joined=$(IFS=,; echo "${recipients[*]}")
    [[ -f $sops_config ]] || printf 'creation_rules: []\n' >"$sops_config"
    if [[ $(REGEX=$path_regex yq '[.creation_rules[] | select(.path_regex == strenv(REGEX))] | length' "$sops_config") != 0 ]]; then
      info ".sops.yaml already has a rule for $KIT_ENV (change recipients there, then: sops updatekeys --input-type dotenv <file>)"
    else
      REGEX=$path_regex AGE=$joined yq -i '.creation_rules += [{"path_regex": strenv(REGEX), "age": strenv(AGE)}]' "$sops_config"
      ok "added $KIT_ENV recipients to .sops.yaml"
    fi
  fi

  if git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    local gitignore=$PROJECT_DIR/.gitignore
    if git -C "$PROJECT_DIR" check-ignore -q "deploy/$KIT_ENV/.env.sops" \
      || git -C "$PROJECT_DIR" check-ignore -q "deploy/$KIT_ENV/env/x.env.sops"; then
      printf '\n# deploykit: encrypted env files are committed\n!deploy/**\n' >>"$gitignore"
      ok "added '!deploy/**' to .gitignore so encrypted env files are committed"
    fi
    if ! git -C "$PROJECT_DIR" check-ignore -q .kit/render; then
      printf '\n# deploykit: rendered env files are plaintext\n.kit/\n' >>"$gitignore"
      ok "added .kit/ to .gitignore"
    fi
  fi

  info "next: kit env pull --env $KIT_ENV (live server) or kit env edit <file> --env $KIT_ENV, then kit check"
}
