# shellcheck shell=bash

# .sops.yaml is the only record of who can decrypt each environment. deploy/team.yml only
# names the age keys in it, so `team list` can show people instead of bare keys.

TEAM_REL=deploy/team.yml
NAME_RE='^[a-z0-9][a-z0-9_-]{0,63}$'
AGE_RE='^age1[0-9a-z]+$'
# Rules as kit init writes them; the capture is the environment name.
RULE_ENVS='.creation_rules | to_entries | .[] | select(.value.path_regex | test("^\^deploy/[a-z0-9-]+/\.\*\\\\\.sops\$$")) | (.value.path_regex | sub("^\^deploy/"; "") | sub("/.*"; "")) + "\t" + (.key | tostring)'

team_setup() {
  need sops yq
  [[ $KIT_ENV =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid environment name: $KIT_ENV"
  SOPS_CONFIG=$PROJECT_DIR/.sops.yaml
  TEAM_FILE=$PROJECT_DIR/$TEAM_REL
  local p
  for p in .sops.yaml "$TEAM_REL" "deploy/$KIT_ENV"; do
    if has_symlink "$p"; then die "$p is or goes through a symlink"; fi
  done
  [[ -f $SOPS_CONFIG ]] || die "no .sops.yaml (run: kit init --env $KIT_ENV --server own|shared --recipient <age key>)"
}

rule_index() {
  local regex="^deploy/$1/.*\\.sops\$" i
  i=$(REGEX=$regex yq '.creation_rules | to_entries | .[] | select(.value.path_regex == strenv(REGEX)) | .key' "$SOPS_CONFIG" | head -n 1)
  [[ -n $i ]] || die ".sops.yaml has no rule for $1 (run: kit init --env $1 --server own|shared --recipient <age key>)"
  [[ $(yq ".creation_rules[$i] | has(\"key_groups\")" "$SOPS_CONFIG") != true ]] \
    || die ".sops.yaml uses key_groups for $1; kit team only manages a plain age: list"
  local first
  first=$(first_rule_for "$1")
  [[ $first == "$i" ]] || die "$(shadowed_message "$1" "$first")"
  printf '%s\n' "$i"
}

# sops encrypts with the first creation rule that matches a file (a rule without path_regex
# matches every file), so an earlier rule decides who can decrypt, not the one kit team edits.
first_rule_for() {
  P="deploy/$1/x.sops" yq '[.creation_rules[] | (.path_regex // "") as $r | strenv(P) | test($r)]
    | to_entries | map(select(.value)) | .[0].key // ""' "$SOPS_CONFIG"
}

shadowed_message() {
  printf '.sops.yaml creation_rules[%s] also matches deploy/%s/ and comes first, so sops encrypts with its keys, not the ones kit team manages; remove that rule or move it below' "$2" "$1"
}

# sops takes age recipients as a comma-separated string, possibly folded over lines; a YAML
# list also appears in hand-edited files.
rule_keys() {
  yq ".creation_rules[$1].age // \"\" | select(tag == \"!!seq\") |= join(\",\")" "$SOPS_CONFIG" \
    | tr ',' '\n' | tr -d ' \t\r' | grep -v '^$' || true
}

write_rule_keys() {
  local i=$1; shift
  AGE=$(IFS=,; echo "$*") yq -i ".creation_rules[$i].age = strenv(AGE)" "$SOPS_CONFIG"
}

name_of_key() {
  [[ -f $TEAM_FILE ]] || return 0
  KEY=$1 yq 'to_entries | .[] | select(.value == strenv(KEY)) | .key' "$TEAM_FILE" | head -n 1
}

key_of_name() {
  [[ -f $TEAM_FILE ]] || return 0
  NAME=$1 yq '.[strenv(NAME)] // ""' "$TEAM_FILE"
}

env_sops_files() {
  [[ -d $PROJECT_DIR/deploy/$1 ]] || return 0
  (cd "$PROJECT_DIR" && find "deploy/$1" -type f -name '*.sops' | LC_ALL=C sort)
}

# From the project root, so .sops.yaml's path_regex matches the relative path.
sops_each() {
  local env=$1 file out failed=()
  shift
  while IFS= read -r file; do
    [[ -n $file ]] || continue
    if ! out=$(cd "$PROJECT_DIR" && sops "$@" "$file" 2>&1); then
      printf '%s\n' "$out" >&2
      failed+=("$file")
    fi
  done < <(env_sops_files "$env")
  ((${#failed[@]} == 0)) || die "sops $1 failed for: ${failed[*]} (is your age key a recipient of $env? fix it and run the same command again)"
}

envs_holding() {
  local key=$1 env i
  while IFS=$'\t' read -r env i; do
    if rule_keys "$i" | grep -qxF "$key"; then printf '%s\n' "$env"; fi
  done < <(yq "$RULE_ENVS" "$SOPS_CONFIG")
}

cmd_team() {
  local sub=${1:-}
  (($#)) && shift
  case $sub in
    add) cmd_team_add "$@" ;;
    remove) cmd_team_remove "$@" ;;
    list) cmd_team_list "$@" ;;
    *) usage >&2; exit 2 ;;
  esac
}

cmd_team_add() {
  (($# == 1 || $# == 2)) || die "usage: kit team add NAME [AGE_KEY] [--env ENV]"
  local name=$1 key=${2:-} known owner i
  [[ $name =~ $NAME_RE ]] || die "team member names are lowercase letters, digits, '_' and '-' (got '$name')"
  team_setup
  known=$(key_of_name "$name")
  if [[ -z $key ]]; then
    [[ -n $known ]] || die "$name is not in $TEAM_REL yet; give their age public key: kit team add $name age1..."
    key=$known
  fi
  [[ $key =~ $AGE_RE ]] || die "not an age public key: $key"
  [[ -z $known || $known == "$key" ]] || die "$name already has a different key in $TEAM_REL; remove them first or pick another name"
  owner=$(name_of_key "$key")
  [[ -z $owner || $owner == "$name" ]] || die "that key already belongs to $owner in $TEAM_REL"

  i=$(rule_index "$KIT_ENV")
  local keys=()
  mapfile -t keys < <(rule_keys "$i")
  if printf '%s\n' "${keys[@]}" | grep -qxF "$key"; then
    info "$name can already decrypt $KIT_ENV; re-syncing its files"
  else
    write_rule_keys "$i" "${keys[@]}" "$key"
  fi
  if [[ ! -f $TEAM_FILE ]]; then
    mkdir -p "$(dirname "$TEAM_FILE")"
    printf '# Names for the age keys in .sops.yaml. Managed by kit team; .sops.yaml decides access.\n{}\n' >"$TEAM_FILE"
  fi
  NAME=$name KEY=$key yq -i '.[strenv(NAME)] = strenv(KEY)' "$TEAM_FILE"
  # .sops.yaml first: updatekeys reads the recipients from it, so a re-run converges.
  sops_each "$KIT_ENV" updatekeys -y --input-type dotenv
  ok "$name can decrypt $KIT_ENV"
  info "commit .sops.yaml, $TEAM_REL and deploy/$KIT_ENV/"
}

cmd_team_list() {
  local json=0
  while (($#)); do
    case $1 in
      --json) json=1; shift ;;
      *) die "team list takes no arguments: $1" ;;
    esac
  done
  ((json)) && need_json
  team_setup
  local env i key name any=0
  local first msg
  local -a env_parts=()
  while IFS=$'\t' read -r env i; do
    any=1
    first=$(first_rule_for "$env")
    if [[ $first != "$i" ]]; then
      msg=$(shadowed_message "$env" "$first")
      err "$msg"
      if ((json)); then
        env_parts+=("$(jq -n --arg name "$env" --arg error "$msg" '{name: $name, recipients: [], error: $error}')")
      fi
      continue
    fi
    if ((!json)); then printf '%s\n' "$env"; fi
    local recipient_rows=""
    while IFS= read -r key; do
      name=$(name_of_key "$key")
      if ((json)); then
        recipient_rows+="${name:-}"$'\t'"$key"$'\n'
      else
        printf '  %-20s %s\n' "${name:-(unnamed)}" "$key"
      fi
    done < <(rule_keys "$i")
    if ((json)); then
      local recipients_json
      recipients_json=$(printf '%s' "$recipient_rows" \
        | jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {name: (if .[0] == "" then null else .[0] end), key: .[1]})')
      env_parts+=("$(jq -n --arg name "$env" --argjson recipients "$recipients_json" \
        '{name: $name, recipients: $recipients}')")
    fi
  done < <(yq "$RULE_ENVS" "$SOPS_CONFIG")
  if ((json)); then
    local envs_json
    if ((${#env_parts[@]})); then
      envs_json=$(printf '%s\n' "${env_parts[@]}" | jq -s -c .)
    else
      envs_json='[]'
    fi
    jq -n --argjson schema "$SCHEMA_VERSION" --argjson envs "$envs_json" \
      '{schema_version: $schema, environments: $envs}'
    ((any)) || info "no environments in .sops.yaml yet"
    return 0
  fi
  ((any)) || info "no environments in .sops.yaml yet"
}

cmd_team_remove() {
  local who="" yes=0
  while (($#)); do
    case $1 in
      --yes) yes=1; shift ;;
      -*) die "unknown option for team remove: $1" ;;
      *) [[ -z $who ]] || die "usage: kit team remove NAME|AGE_KEY [--env ENV] [--yes]"; who=$1; shift ;;
    esac
  done
  [[ -n $who ]] || die "usage: kit team remove NAME|AGE_KEY [--env ENV] [--yes]"
  team_setup
  local key name
  if [[ $who =~ $AGE_RE ]]; then
    key=$who name=$(name_of_key "$key")
  else
    [[ $who =~ $NAME_RE ]] || die "not a team member name or age key: $who"
    name=$who key=$(key_of_name "$name")
    [[ -n $key ]] || die "$name is not in $TEAM_REL (kit team list shows who is)"
  fi
  local label=${name:-$key}
  if [[ $name == ci && $yes == 0 ]]; then
    die "removing ci stops CI deploying $KIT_ENV; pass --yes if that is what you want"
  fi

  local i keys=() kept=() k
  i=$(rule_index "$KIT_ENV")
  mapfile -t keys < <(rule_keys "$i")
  for k in "${keys[@]}"; do [[ $k == "$key" ]] || kept+=("$k"); done
  if ((${#kept[@]} == ${#keys[@]})); then
    info "$label is not a recipient of $KIT_ENV; rotating its data keys anyway, in case an earlier remove stopped halfway"
  else
    ((${#kept[@]})) || die "$label is the only recipient of $KIT_ENV; add someone else first, or nobody could decrypt it"
    write_rule_keys "$i" "${kept[@]}"
  fi

  # updatekeys takes the key off each file; rotate then replaces the data key, which the removed
  # person may have kept, and re-encrypts every value with the new one.
  sops_each "$KIT_ENV" updatekeys -y --input-type dotenv
  sops_each "$KIT_ENV" rotate -i --input-type dotenv --output-type dotenv
  if [[ -n $name && -z $(envs_holding "$key") ]]; then
    NAME=$name yq -i 'del(.[strenv(NAME)])' "$TEAM_FILE"
  fi
  ok "$label can no longer decrypt the current files in deploy/$KIT_ENV/"

  warn "$label can still read every value below from git history. Rotate each one at the service that issued it, or with kit env set FILE KEY --generate hex32 for values only the app uses:"
  local file
  while IFS= read -r file; do
    [[ -n $file ]] || continue
    k=${file#deploy/"$KIT_ENV"/}
    printf '  %s\n' "${k%.sops}"
    encrypted_keys "$PROJECT_DIR/$file" | sed 's/^/    /'
  done < <(env_sops_files "$KIT_ENV")
  info "commit this on its own: rotating rewrote every value line, so open branches that touch these files will conflict"
}
