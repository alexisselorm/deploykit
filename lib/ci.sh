# shellcheck shell=bash

# ssh looks a server up as "host" on port 22 and as "[host]:port" on any other port, so the
# secret carries both forms and keeps working if the port moves.
cmd_ci_known_hosts() {
  (($# == 0)) || die "ci known-hosts takes no arguments besides --env"
  require_valid_manifest
  require_target
  need ssh-keyscan ssh-keygen
  local scanned
  scanned=$(ssh-keyscan -p "$TARGET_PORT" "$TARGET_HOST" 2>/dev/null | grep -v '^#' || true)
  [[ -n $scanned ]] || die "ssh-keyscan got no host keys from $TARGET_HOST:$TARGET_PORT"

  local line key
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    key=${line#* }
    printf '%s %s\n' "$TARGET_HOST" "$key"
    printf '[%s]:%s %s\n' "$TARGET_HOST" "$TARGET_PORT" "$key"
  done <<<"$scanned" | sort -u

  ssh-keygen -lf - <<<"$scanned" >&2
  info "compare these fingerprints with the server's own (ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub, run on it),"
  info "then store them: kit ci known-hosts --env $KIT_ENV | gh secret set VPS_KNOWN_HOSTS --env $KIT_ENV"
}
