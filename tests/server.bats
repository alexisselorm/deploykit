#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_env
  setup_fake_server
  yq -i '.environments.prod.server = "own"' deploy/manifest.yml
}

@test "installs Traefik and the traefik-public network on an own server" {
  NO_TRAEFIK=1 run kit server traefik --email ops@example.com
  [ "$status" -eq 0 ]
  [ -f "$FAKE_DOCKER/network" ]
  [ "$(cat "$FAKE_DOCKER/traefik")" = started ]
  grep -qx 'ACME_EMAIL=ops@example.com' "$REMOTE_HOME/apps/traefik/.env"
  grep -q 'certresolver\|certificatesresolvers.letsencrypt' "$REMOTE_HOME/apps/traefik/docker-compose.yml"
}

@test "after installing Traefik the project deploys to its new server" {
  NO_TRAEFIK=1 kit server traefik --email ops@example.com
  NO_TRAEFIK=1 run kit deploy
  [ "$status" -eq 0 ]
}

@test "never installs Traefik on a shared server" {
  yq -i '.environments.prod.server = "shared"' deploy/manifest.yml
  run kit server traefik --email ops@example.com
  [ "$status" -eq 1 ]
  [[ $output == *"only an own server"* ]]
}

@test "refuses when something else already serves port 443" {
  PORT_443_TAKEN=1 run kit server traefik --email ops@example.com
  [ "$status" -ne 0 ]
  [[ $output == *"already publishes port 443"* ]]
  [ ! -f "$FAKE_DOCKER/traefik" ]
}

@test "needs a Let's Encrypt email" {
  run kit server traefik --email not-an-email
  [ "$status" -eq 1 ]
}
