# shellcheck shell=bash
# deploykit shell library.
#
# Source this file to use every kit command as a shell function:
#
#   source /usr/local/lib/deploykit/deploykit.sh
#   kit_check
#   kit_deploy --env prod
#
# Each call runs in a subshell with the kit's own strict-mode settings, so a failing
# command returns non-zero instead of exiting the caller and no helper names land in
# the caller's shell. The `kit` function takes the same arguments as the CLI.
#
# Set DEPLOYKIT_HOME to install location only when this file was copied somewhere that
# does not contain VERSION, bin, lib and remote next to it.

DEPLOYKIT_HOME=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)

kit() (
  set -euo pipefail
  local root=$DEPLOYKIT_HOME

  if [[ ! -r $root/VERSION ]]; then
    printf 'error: %s/VERSION is missing; reinstall deploykit\n' "$root" >&2
    exit 1
  fi

  KIT_ROOT=$root
  KIT_VERSION=$(cat "$root/VERSION")
  # shellcheck source=lib/common.sh
  source "$root/lib/common.sh"
  # shellcheck source=lib/json.sh
  source "$root/lib/json.sh"
  # shellcheck source=lib/project.sh
  source "$root/lib/project.sh"
  # shellcheck source=lib/info.sh
  source "$root/lib/info.sh"
  # shellcheck source=lib/envfiles.sh
  source "$root/lib/envfiles.sh"
  # shellcheck source=lib/deploy.sh
  source "$root/lib/deploy.sh"
  # shellcheck source=lib/init.sh
  source "$root/lib/init.sh"
  # shellcheck source=lib/server.sh
  source "$root/lib/server.sh"
  # shellcheck source=lib/ci.sh
  source "$root/lib/ci.sh"
  # shellcheck source=lib/team.sh
  source "$root/lib/team.sh"
  # shellcheck source=lib/tui.sh
  source "$root/lib/tui.sh"
  # shellcheck source=lib/cli.sh
  source "$root/lib/cli.sh"

  main "$@"
)

deploykit() { kit "$@"; }

kit_check() { kit check "$@"; }
kit_info() { kit info "$@"; }
kit_render() { kit render "$@"; }
kit_deploy() { kit deploy "$@"; }
kit_rollback() { kit rollback "$@"; }
kit_status() { kit status "$@"; }
kit_logs() { kit logs "$@"; }
kit_init() { kit init "$@"; }
kit_version() { kit version "$@"; }

kit_env() { kit env "$@"; }
kit_env_pull() { kit env pull "$@"; }
kit_env_import() { kit env import "$@"; }
kit_env_diff() { kit env diff "$@"; }
kit_env_list() { kit env list "$@"; }
kit_env_set() { kit env set "$@"; }
kit_env_unset() { kit env unset "$@"; }
kit_env_edit() { kit env edit "$@"; }

kit_team() { kit team "$@"; }
kit_team_list() { kit team list "$@"; }
kit_team_add() { kit team add "$@"; }
kit_team_remove() { kit team remove "$@"; }

kit_tui() { kit tui "$@"; }

kit_server_traefik() { kit server traefik "$@"; }
kit_ci_known_hosts() { kit ci known-hosts "$@"; }
