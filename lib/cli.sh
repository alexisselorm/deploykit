# shellcheck shell=bash

usage() {
  cat <<'EOF'
usage: kit [-C DIR] COMMAND [--env ENV] [options]

  init --server own|shared [--recipient AGE_KEY]... [--dir DIR] [--project NAME]
                               set up a project or environment; --server also records a move
  check [--json]               compare env files with their .example files, compose and manifest
  info [--json]                project summary, environments and resolved targets (no SSH)
  render [--out DIR]           decrypt env files into a deploy bundle (default .kit/render/ENV)
  deploy [--tag TAG] [--dry-run [--json]]
                               render, upload, deploy; restores the running release and its
                               files if unhealthy. --dry-run lists what would be recreated
  rollback                     switch the server back to the previous release
  status [--json]              show the running release on the server
  logs [SERVICE]... [-f] [-n N] [--since T] [--until T] [-t] [--no-log-prefix]
                               the server's docker compose logs, on stdout

  env pull [--force]           encrypt the server's env files into deploy/ENV/ (never on disk in plaintext)
  env import DIR               same, from a local copy of the server's app directory
  env diff [--json]            which keys differ between the repo and the server (no values shown)
  env list [--json]            keys per env file against its .example
  env set FILE KEY [--generate hex32|hex64|base64-32]
                               value from stdin; also sets keys listed with it under match
  env unset FILE KEY           remove a variable (and the keys listed with it under match)
  env edit FILE                open a decrypted env file in $EDITOR

  team list [--json]           who can decrypt each environment, by name
  team add NAME [AGE_KEY]      let NAME decrypt ENV (the key is remembered in deploy/team.yml)
  team remove NAME|AGE_KEY [--yes]
                               revoke: take the key off ENV, rotate its data keys, and list the
                               values to rotate, which git history still holds

  tui [options]                open the terminal UI (kit-tui)

  server traefik --email ADDR  install the server-wide Traefik on an own server
  ci known-hosts               host key lines for the VPS_KNOWN_HOSTS secret

  version

ENV defaults to prod. The server comes from environments.ENV in deploy/manifest.yml;
VPS_HOST, VPS_USER and VPS_PORT only fill fields the manifest leaves out.
EOF
}

main() {
  PROJECT_DIR=$PWD
  KIT_ENV=prod

  while (($#)); do
    case $1 in
      -C) [[ -d ${2:-} ]] || die "-C needs a directory"; PROJECT_DIR=$(cd "$2" && pwd); shift 2 ;;
      -h | --help) usage; return ;;
      *) break ;;
    esac
  done

  local command=${1:-}
  (($#)) && shift
  local args=()
  while (($#)); do
    case $1 in
      --env | -e) [[ -n ${2:-} ]] || die "--env needs a value"; KIT_ENV=$2; shift 2 ;;
      --env=*) KIT_ENV=${1#--env=}; shift ;;
      -C) [[ -d ${2:-} ]] || die "-C needs a directory"; PROJECT_DIR=$(cd "$2" && pwd); shift 2 ;;
      *) args+=("$1"); shift ;;
    esac
  done
  set -- "${args[@]+"${args[@]}"}"

  case $command in
    version) echo "deploykit $KIT_VERSION"; return ;;
    "" | help) usage; return ;;
  esac

  need yq
  case $command in
    check) cmd_check "$@" ;;
    info) cmd_info "$@" ;;
    render) cmd_render "$@" ;;
    deploy) cmd_deploy "$@" ;;
    rollback) cmd_rollback "$@" ;;
    status) cmd_status "$@" ;;
    logs) cmd_logs "$@" ;;
    init) cmd_init "$@" ;;
    team) cmd_team "$@" ;;
    env)
      local sub=${1:-}
      (($#)) && shift
      case $sub in
        pull) cmd_env_pull "$@" ;;
        import) cmd_env_import "$@" ;;
        diff) cmd_env_diff "$@" ;;
        list) cmd_env_list "$@" ;;
        set) cmd_env_set "$@" ;;
        unset) cmd_env_unset "$@" ;;
        edit) cmd_env_edit "$@" ;;
        *) usage >&2; exit 2 ;;
      esac
      ;;
    ci)
      local sub=${1:-}
      (($#)) && shift
      case $sub in
        known-hosts) cmd_ci_known_hosts "$@" ;;
        *) usage >&2; exit 2 ;;
      esac
      ;;
    tui) cmd_tui "$@" ;;
    server)
      local sub=${1:-}
      (($#)) && shift
      case $sub in
        traefik) cmd_server_traefik "$@" ;;
        *) usage >&2; exit 2 ;;
      esac
      ;;
    *) err "unknown command: $command"; usage >&2; exit 2 ;;
  esac
}
