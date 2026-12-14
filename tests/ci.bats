#!/usr/bin/env bats

load helpers

setup() {
  setup_project
  init_env
  SHIMS=$BATS_TEST_TMPDIR/shims
  mkdir -p "$SHIMS"
  cat >"$SHIMS/ssh-keyscan" <<'EOF'
#!/usr/bin/env bash
port=22
while [[ $1 == -* ]]; do [[ $1 == -p ]] && port=$2; shift 2; done
if ((port == 22)); then h=$1; else h="[$1]:$port"; fi
echo "# $1:$port SSH-2.0-OpenSSH"
echo "$h ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
EOF
  chmod +x "$SHIMS/ssh-keyscan"
  export PATH=$SHIMS:$PATH
}

@test "known-hosts prints both host forms for the manifest's server" {
  yq -i '.environments.prod.port = 2222' deploy/manifest.yml
  run --separate-stderr kit ci known-hosts
  [ "$status" -eq 0 ]
  [[ $output == *"vps.example.com ssh-ed25519 AAAA"* ]]
  [[ $output == *"[vps.example.com]:2222 ssh-ed25519 AAAA"* ]]
  [[ $stderr == *"SHA256:"* ]]
  [[ $output != *"#"* ]]
}
