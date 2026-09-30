# shellcheck shell=bash

# One Traefik per own server, shared by every project on it through the traefik-public
# network. Projects keep the same compose layout on a shared VPS and on their own server, so
# moving between the two never touches the project.
cmd_server_traefik() {
  local email=""
  while (($#)); do
    case $1 in
      --email) email=${2:-}; shift 2 || die "--email needs an address" ;;
      *) die "unknown option for server traefik: $1" ;;
    esac
  done
  [[ $email =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] \
    || die "usage: kit server traefik --email you@example.com [--env ENV]  (Let's Encrypt account)"
  require_valid_manifest
  [[ $SERVER == own ]] || die "environments.$KIT_ENV.server is '$SERVER'; only an own server gets a kit-managed Traefik"
  [[ $TRAEFIK == external ]] || die "this project bundles its own Traefik (traefik: bundled)"
  require_target
  need tar

  local stage
  stage=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf -- '$stage'" EXIT
  cp "$KIT_ROOT/remote/traefik/docker-compose.yml" "$stage/docker-compose.yml"
  printf 'ACME_EMAIL=%s\n' "$email" >"$stage/.env"

  info "installing Traefik on $TARGET_HOST in apps/traefik"
  tar -C "$stage" -czf - . | ssh_target "mkdir -p apps/traefik && tar -xzf - -C apps/traefik" \
    || die "upload failed"
  ssh_target 'bash -s' <<'REMOTE'
set -euo pipefail
cd apps/traefik
if docker ps --format '{{.Names}} {{.Ports}}' | grep -v '^traefik ' | grep -qE '(0\.0\.0\.0|\[::\]):443->'; then
  echo "error: another container already publishes port 443; not installing a second Traefik" >&2
  exit 1
fi
docker network inspect traefik-public >/dev/null 2>&1 || docker network create traefik-public >/dev/null
docker compose up -d --wait --wait-timeout 60
docker compose ps
REMOTE
  ok "Traefik is running on $TARGET_HOST; projects with traefik: external can deploy there"
}
