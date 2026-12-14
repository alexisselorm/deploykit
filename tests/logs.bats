#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_env
  setup_fake_server
  seed_remote_app
}

@test "logs prints the service's compose logs on stdout and the target on stderr" {
  run --separate-stderr kit logs api --tail 50 --since 1h
  [ "$status" -eq 0 ]
  [ "$output" = "logs --tail 50 --since 1h api" ]
  [[ $stderr == *"target: deploy@vps.example.com"* ]]
}

@test "logs runs compose in the app directory with the project's compose file" {
  kit logs 2>/dev/null
  grep -q '^cd apps/sample-app && docker compose -f docker-compose.prod.yml logs$' "$REMOTE_HOME/.ssh-argv"
}

@test "piped logs get no remote terminal" {
  kit logs api 2>/dev/null | cat
  run grep -q RequestTTY "$REMOTE_HOME/.ssh-options"
  [ "$status" -ne 0 ]
}

@test "logs in a terminal get a remote terminal, keeping the caller's ssh options" {
  KIT_SSH_OPTS="-o ConnectTimeout=5" SHELL=/bin/bash script -qec "$KIT_REPO/bin/kit logs api" /dev/null </dev/null
  grep -q -- '-o ConnectTimeout=5 -o RequestTTY=force -- deploy@' "$REMOTE_HOME/.ssh-options"
}

@test "logs works on a server the kit has never deployed to" {
  run kit logs worker
  [ "$status" -eq 0 ]
  [ ! -e "$REMOTE_HOME/$APP_DIR_REL/.kit/remote.sh" ]
}

@test "logs refuses an unknown service before connecting" {
  run kit logs backend
  [ "$status" -eq 1 ]
  [[ $output == *"no service 'backend' in docker-compose.prod.yml (services: "*"api"* ]]
  [ ! -e "$REMOTE_HOME/.ssh-argv" ]
}

@test "logs refuses options it does not pass through" {
  run kit logs api --rm
  [ "$status" -eq 1 ]
  [[ $output == *"unknown option for logs: --rm"* ]]
}

@test "logs arguments cannot run commands on the server" {
  run kit logs --since '1h; touch pwned' api
  [ "$status" -eq 0 ]
  [ ! -e "$REMOTE_HOME/apps/sample-app/pwned" ]
  [ ! -e "$REMOTE_HOME/pwned" ]
}
