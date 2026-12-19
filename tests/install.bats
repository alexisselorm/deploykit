#!/usr/bin/env bats

load helpers

VERSION=$(cat "$KIT_REPO/VERSION")

install() { # prefix [extra install.sh args...]
  local prefix=$1
  shift
  sh "$KIT_REPO/install.sh" "$@" --prefix "$prefix"
}

@test "installing from a checkout installs a self-contained kit and library" {
  prefix=$BATS_TEST_TMPDIR/prefix
  run install "$prefix" --from "$KIT_REPO"
  [ "$status" -eq 0 ]
  [[ $output == *"installed deploykit $VERSION"* ]]
  [ -L "$prefix/bin/kit" ]
  [ -f "$prefix/lib/deploykit/deploykit.sh" ]
  [ -f "$prefix/lib/deploykit/lib/cli.sh" ]
  [ -f "$prefix/lib/deploykit/lib/tui.sh" ]
  [ -f "$prefix/lib/deploykit/remote/traefik/docker-compose.yml" ]
  [ -f "$prefix/lib/deploykit/scripts/install-deps.sh" ]
  [ -f "$prefix/lib/deploykit/tui/pyproject.toml" ]
  [ -f "$prefix/lib/deploykit/tui/requirements.txt" ]
  [ ! -e "$prefix/lib/deploykit/.git" ]
  [ ! -e "$prefix/lib/deploykit/tests" ]
  [ ! -e "$prefix/lib/deploykit/tui/tests" ]

  run sh -c 'cd / && "$1" version' _ "$prefix/bin/kit"
  [ "$status" -eq 0 ]
  [ "$output" = "deploykit $VERSION" ]

  run bash -c 'cd / && source "$1" && kit version' _ "$prefix/lib/deploykit/deploykit.sh"
  [ "$status" -eq 0 ]
  [ "$output" = "deploykit $VERSION" ]
}

@test "the installed kit runs a real command from outside the repository" {
  setup_project
  init_env
  prefix=$BATS_TEST_TMPDIR/prefix
  install "$prefix" --from "$KIT_REPO" >/dev/null

  out=$BATS_TEST_TMPDIR/render
  run "$prefix/bin/kit" render --out "$out" --env prod
  [ "$status" -eq 0 ]
  [ -f "$out/.kit/remote.sh" ]
  [ -f "$out/env/api.env" ]

  run bash -c 'source "$1" && kit_check -C "$2" --env prod' _ "$prefix/lib/deploykit/deploykit.sh" "$PROJECT"
  [ "$status" -eq 0 ]
  [[ $output == *"consistent"* ]]
}

@test "installer builds and installs the release tarball with its checksum" {
  command -v make >/dev/null || skip "make not installed"
  dist=$BATS_TEST_TMPDIR/dist
  run make -C "$KIT_REPO" dist DISTDIR="$dist"
  [ "$status" -eq 0 ]
  [ -f "$dist/deploykit-$VERSION.tar.gz" ]
  [ -f "$dist/deploykit-$VERSION.tar.gz.sha256" ]

  prefix=$BATS_TEST_TMPDIR/prefix
  run install "$prefix" --from "$dist/deploykit-$VERSION.tar.gz"
  [ "$status" -eq 0 ]
  [ "$("$prefix/bin/kit" version)" = "deploykit $VERSION" ]
}

@test "installer downloads a versioned release from a release base URL" {
  command -v make >/dev/null || skip "make not installed"
  dist=$BATS_TEST_TMPDIR/dist
  make -C "$KIT_REPO" dist DISTDIR="$dist" >/dev/null
  releases=$BATS_TEST_TMPDIR/releases
  mkdir -p "$releases/v$VERSION"
  cp "$dist/deploykit-$VERSION.tar.gz" "$dist/deploykit-$VERSION.tar.gz.sha256" "$releases/v$VERSION/"

  prefix=$BATS_TEST_TMPDIR/prefix
  run install "$prefix" --version "v$VERSION" --base-url "file://$releases"
  [ "$status" -eq 0 ]
  [[ $output == *"downloading file://$releases/v$VERSION/deploykit-$VERSION.tar.gz"* ]]
  [ "$("$prefix/bin/kit" version)" = "deploykit $VERSION" ]
}

@test "installer refuses a tarball whose checksum does not match" {
  command -v make >/dev/null || skip "make not installed"
  dist=$BATS_TEST_TMPDIR/dist
  make -C "$KIT_REPO" dist DISTDIR="$dist" >/dev/null
  bad=$BATS_TEST_TMPDIR/bad
  mkdir -p "$bad"
  cp "$dist/deploykit-$VERSION.tar.gz" "$bad/"
  printf '%064d  deploykit-%s.tar.gz\n' 0 "$VERSION" >"$bad/deploykit-$VERSION.tar.gz.sha256"

  prefix=$BATS_TEST_TMPDIR/prefix
  run install "$prefix" --from "$bad/deploykit-$VERSION.tar.gz"
  [ "$status" -ne 0 ]
  [[ $output == *"checksum mismatch"* ]]
  [ ! -e "$prefix/lib/deploykit" ]
  [ ! -e "$prefix/bin/kit" ]
}

@test "installer refuses plain HTTP release URLs" {
  prefix=$BATS_TEST_TMPDIR/prefix
  run install "$prefix" --version "$VERSION" --base-url http://example.invalid
  [ "$status" -ne 0 ]
  [[ $output == *"refusing to download over an insecure or unsupported URL"* ]]
  [ ! -e "$prefix/lib/deploykit" ]
  [ ! -e "$prefix/bin/kit" ]
}

@test "installer refuses archives with links or paths outside the archive" {
  prefix=$BATS_TEST_TMPDIR/prefix
  mkdir -p "$BATS_TEST_TMPDIR/linkdir"
  ln -s /etc/passwd "$BATS_TEST_TMPDIR/linkdir/passwd"
  tar -C "$BATS_TEST_TMPDIR/linkdir" -czf "$BATS_TEST_TMPDIR/links.tar.gz" .
  run install "$prefix" --from "$BATS_TEST_TMPDIR/links.tar.gz"
  [ "$status" -ne 0 ]
  [[ $output == *"symbolic or hard links"* ]]
  [ ! -e "$prefix/lib/deploykit" ]

  mkdir -p "$BATS_TEST_TMPDIR/evildir"
  : >"$BATS_TEST_TMPDIR/evildir/VERSION"
  tar -C "$BATS_TEST_TMPDIR/evildir" -czf "$BATS_TEST_TMPDIR/evil.tar.gz" \
    --transform='flags=r;s|^|../|' . 2>/dev/null
  run install "$prefix" --from "$BATS_TEST_TMPDIR/evil.tar.gz"
  [ "$status" -ne 0 ]
  [[ $output == *"path outside its directory"* ]]
  [ ! -e "$prefix/lib/deploykit" ]
}

@test "installer refuses a version that does not match the source" {
  prefix=$BATS_TEST_TMPDIR/prefix
  run install "$prefix" --from "$KIT_REPO" --version 9.9.9
  [ "$status" -ne 0 ]
  [[ $output == *"contains deploykit $VERSION, not 9.9.9"* ]]
  [ ! -e "$prefix/lib/deploykit" ]
}

@test "installer replaces an old git-clone symlink and refuses a regular file without --force" {
  prefix=$BATS_TEST_TMPDIR/prefix
  mkdir -p "$prefix/bin" "$prefix/old"
  ln -s "$prefix/old/bin/kit" "$prefix/bin/kit"
  run install "$prefix" --from "$KIT_REPO"
  [ "$status" -eq 0 ]
  [ "$(readlink "$prefix/bin/kit")" = "$prefix/lib/deploykit/bin/kit" ]

  other=$BATS_TEST_TMPDIR/other
  mkdir -p "$other/bin"
  printf '#!/bin/sh\n' >"$other/bin/kit"
  run install "$other" --from "$KIT_REPO"
  [ "$status" -ne 0 ]
  [[ $output == *"exists and is not a symlink"* ]]
  run install "$other" --from "$KIT_REPO" --force
  [ "$status" -eq 0 ]
  [ "$("$other/bin/kit" version)" = "deploykit $VERSION" ]
}

@test "uninstall removes the installation and kit link and leaves other files" {
  prefix=$BATS_TEST_TMPDIR/prefix
  install "$prefix" --from "$KIT_REPO" >/dev/null
  mkdir -p "$prefix/bin"
  : >"$prefix/bin/other"

  run sh "$KIT_REPO/install.sh" --uninstall --prefix "$prefix"
  [ "$status" -eq 0 ]
  [[ $output == *"removed $prefix/bin/kit"* ]]
  [[ $output == *"removed $prefix/lib/deploykit"* ]]
  [ ! -e "$prefix/lib/deploykit" ]
  [ ! -e "$prefix/bin/kit" ]
  [ -f "$prefix/bin/other" ]

  run sh "$KIT_REPO/install.sh" --uninstall --prefix "$prefix"
  [ "$status" -eq 0 ]
  [[ $output == *"no deploykit installation"* ]]
}

@test "uninstall leaves a kit link that belongs to another install" {
  prefix=$BATS_TEST_TMPDIR/prefix
  mkdir -p "$prefix/bin"
  ln -s "$BATS_TEST_TMPDIR/elsewhere/bin/kit" "$prefix/bin/kit"
  run sh "$KIT_REPO/install.sh" --uninstall --prefix "$prefix"
  [ "$status" -eq 0 ]
  [[ $output == *"left $prefix/bin/kit"* ]]
  [ -L "$prefix/bin/kit" ]
}

@test "installer --with-tui creates a launcher and uninstall removes it" {
  fake=$BATS_TEST_TMPDIR/fakebin
  mkdir -p "$fake"
  cat >"$fake/python3" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-c" ]; then exit 0; fi
if [ "${1:-}" = "-m" ] && [ "${2:-}" = "venv" ]; then
  mkdir -p "$3/bin"
  cat >"$3/bin/python" <<'PY'
#!/bin/sh
for arg in "$@"; do
  if [ "$arg" = "--version" ]; then echo "deploykit-tui 0.1.0"; exit 0; fi
done
exit 0
PY
  chmod +x "$3/bin/python"
  exit 0
fi
exit 0
EOF
  chmod +x "$fake/python3"
  # The installer prefers uv when present; fake it too so the test never hits the network.
  cat >"$fake/uv" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "venv" ]; then
  for dir in "$@"; do :; done
  exec python3 -m venv "$dir"
fi
exit 0
EOF
  chmod +x "$fake/uv"

  prefix=$BATS_TEST_TMPDIR/prefix
  run env PATH="$fake:$PATH" sh "$KIT_REPO/install.sh" --from "$KIT_REPO" --prefix "$prefix" --with-tui
  [ "$status" -eq 0 ]
  [[ $output == *"tui:     $prefix/bin/kit-tui"* ]]
  [ -L "$prefix/bin/kit-tui" ]
  [ "$(readlink "$prefix/bin/kit-tui")" = "$prefix/lib/deploykit/bin/kit-tui" ]
  [ -x "$prefix/lib/deploykit/bin/kit-tui" ]
  run grep -q 'deploykit_tui' "$prefix/lib/deploykit/bin/kit-tui"
  [ "$status" -eq 0 ]
  run "$prefix/bin/kit-tui" --version
  [ "$status" -eq 0 ]
  [ "$output" = "deploykit-tui 0.1.0" ]

  run sh "$KIT_REPO/install.sh" --uninstall --prefix "$prefix"
  [ "$status" -eq 0 ]
  [[ $output == *"removed $prefix/bin/kit-tui"* ]]
  [ ! -e "$prefix/bin/kit-tui" ]
  [ ! -e "$prefix/lib/deploykit" ]
}
