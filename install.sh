#!/bin/sh
# Installs deploykit's library and the kit command without cloning the repository:
#
#   curl -fsSL https://raw.githubusercontent.com/alexisselorm/deploykit/main/install.sh | sh
#
# Downloads the release tarball and its checksum from GitHub, verifies it, and installs
# under PREFIX/lib/deploykit with a kit symlink in PREFIX/bin (default ~/.local).
set -eu

REPO=${DEPLOYKIT_REPO:-alexisselorm/deploykit}
BASE_URL=${DEPLOYKIT_BASE_URL:-https://github.com/alexisselorm/deploykit/releases/download}

PREFIX=${PREFIX:-}
BIN_DIR=
WANT_VERSION=
FROM=
UNINSTALL=0
WITH_DEPS=0
WITH_TUI=0
FORCE=0

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
usage: install.sh [options]

Installs deploykit's library and the kit command.

  --from DIR|TARBALL   install from a local checkout or release tarball (no network)
  --version VER        release version or tag to install (default: latest)
  --prefix DIR         install under DIR/lib/deploykit and link kit in DIR/bin
                       (default: ~/.local)
  --bin-dir DIR        put the kit link in DIR instead of PREFIX/bin
  --base-url URL       release download base, https:// or file://
                       (default: https://github.com/alexisselorm/deploykit/releases/download)
  --with-deps          also install the pinned yq and sops into the bin directory
  --with-tui           also install the terminal UI (needs python3 >= 3.11 and PyPI access)
  --force              replace an existing regular file at BIN_DIR/kit instead of refusing
  --uninstall          remove an installation under PREFIX (and the kit link)
  -h, --help           show this help

Examples:
  install.sh                              latest release into ~/.local
  install.sh --version 2.5.1 --prefix /usr/local
  install.sh --from .                     from the current checkout
  install.sh --with-tui                   also install kit-tui
  install.sh --uninstall
EOF
}

while [ $# -gt 0 ]; do
  case $1 in
    --from) [ $# -ge 2 ] || die "--from needs a directory or tarball"; FROM=$2; shift 2 ;;
    --from=*) FROM=${1#*=}; shift ;;
    --version) [ $# -ge 2 ] || die "--version needs a value"; WANT_VERSION=$2; shift 2 ;;
    --version=*) WANT_VERSION=${1#*=}; shift ;;
    --prefix) [ $# -ge 2 ] || die "--prefix needs a directory"; PREFIX=$2; shift 2 ;;
    --prefix=*) PREFIX=${1#*=}; shift ;;
    --bin-dir) [ $# -ge 2 ] || die "--bin-dir needs a directory"; BIN_DIR=$2; shift 2 ;;
    --bin-dir=*) BIN_DIR=${1#*=}; shift ;;
    --base-url) [ $# -ge 2 ] || die "--base-url needs a URL"; BASE_URL=$2; shift 2 ;;
    --base-url=*) BASE_URL=${1#*=}; shift ;;
    --with-deps) WITH_DEPS=1; shift ;;
    --with-tui) WITH_TUI=1; shift ;;
    --force) FORCE=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

[ -n "$PREFIX" ] || {
  [ -n "${HOME:-}" ] || die "HOME is not set; pass --prefix"
  PREFIX=$HOME/.local
}

abspath() {
  case $1 in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "$(pwd)" "$1" ;;
  esac
}

PREFIX=$(abspath "$PREFIX")
while [ "$PREFIX" != / ] && [ "${PREFIX%/}" != "$PREFIX" ]; do PREFIX=${PREFIX%/}; done
[ -n "$BIN_DIR" ] || BIN_DIR=$PREFIX/bin
BIN_DIR=$(abspath "$BIN_DIR")
while [ "$BIN_DIR" != / ] && [ "${BIN_DIR%/}" != "$BIN_DIR" ]; do BIN_DIR=${BIN_DIR%/}; done
[ "$PREFIX" != / ] || [ -n "$BIN_DIR" ] || BIN_DIR=/bin

LIBDIR=$PREFIX/lib/deploykit

if [ "$UNINSTALL" -eq 1 ]; then
  [ -z "$FROM" ] || die "--uninstall cannot be combined with --from"
  [ -z "$WANT_VERSION" ] || die "--uninstall cannot be combined with --version"
  if [ -L "$BIN_DIR/kit" ]; then
    link_target=$(readlink "$BIN_DIR/kit" 2>/dev/null || true)
    if [ "$link_target" = "$LIBDIR/bin/kit" ]; then
      rm -f "$BIN_DIR/kit"
      say "removed $BIN_DIR/kit"
    else
      say "left $BIN_DIR/kit (points to $link_target)"
    fi
  fi
  if [ -L "$BIN_DIR/kit-tui" ]; then
    tui_target=$(readlink "$BIN_DIR/kit-tui" 2>/dev/null || true)
    if [ "$tui_target" = "$LIBDIR/bin/kit-tui" ]; then
      rm -f "$BIN_DIR/kit-tui"
      say "removed $BIN_DIR/kit-tui"
    else
      say "left $BIN_DIR/kit-tui (points to $tui_target)"
    fi
  fi
  if [ -e "$LIBDIR" ] || [ -L "$LIBDIR" ]; then
    rm -rf "$LIBDIR"
    say "removed $LIBDIR"
  else
    say "no deploykit installation at $LIBDIR"
  fi
  exit 0
fi

if [ -e "$BIN_DIR/kit" ] && [ ! -L "$BIN_DIR/kit" ] && [ "$FORCE" -eq 0 ]; then
  die "$BIN_DIR/kit exists and is not a symlink; remove it or pass --force"
fi
if [ "$WITH_TUI" -eq 1 ] && [ -e "$BIN_DIR/kit-tui" ] && [ ! -L "$BIN_DIR/kit-tui" ] && [ "$FORCE" -eq 0 ]; then
  die "$BIN_DIR/kit-tui exists and is not a symlink; remove it or pass --force"
fi

normalize_version() {
  _v=${1#v}
  case $_v in
    ''|.*|*[!0-9A-Za-z.+-]*) die "invalid version: $1" ;;
  esac
  printf '%s\n' "$_v"
}

REQUESTED_VERSION=
if [ -n "$WANT_VERSION" ] && [ "$WANT_VERSION" != latest ]; then
  REQUESTED_VERSION=$(normalize_version "$WANT_VERSION")
fi

WORK=
cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT
trap 'cleanup; exit 1' HUP INT TERM

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$1" | awk '{print $NF}'
  else
    die "no sha256sum, shasum or openssl found to verify $1"
  fi
}

verify_sha256() {
  _file=$1 _sumfile=$2
  [ -f "$_sumfile" ] || die "checksum file not found: $_sumfile"
  _expected=$(awk 'NR == 1 { print $1 }' "$_sumfile")
  case $_expected in
    ''|*[!0-9a-fA-F]*) die "invalid checksum file: $_sumfile" ;;
  esac
  [ ${#_expected} -eq 64 ] || die "invalid checksum file: $_sumfile"
  _actual=$(sha256_file "$_file")
  if [ "$(printf '%s' "$_expected" | tr 'A-F' 'a-f')" != "$_actual" ]; then
    die "checksum mismatch for $_file: expected $_expected, got $_actual"
  fi
}

require_tree() {
  _dir=$1
  for _item in deploykit.sh VERSION bin/kit lib/cli.sh remote/remote.sh \
    remote/traefik/docker-compose.yml scripts/install-deps.sh tui/pyproject.toml tui/requirements.txt tui/uv.lock; do
    [ -e "$_dir/$_item" ] || die "$_dir is not a complete deploykit tree (missing $_item)"
  done
}

fetch_file() {
  _url=$1 _dest=$2
  case $_url in
    https://*)
      curl --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 -fsSL -o "$_dest" "$_url"
      ;;
    file://*)
      curl -fsSL -o "$_dest" "$_url"
      ;;
    *)
      die "refusing to download over an insecure or unsupported URL: $_url (use https:// or file://)"
      ;;
  esac
}

validate_archive() {
  _archive=$1
  _paths=$(tar -tzf "$_archive") || die "could not read archive: $_archive"
  if printf '%s\n' "$_paths" | grep -Eq '(^/|(^|/)\.\.(/|$)|\\)'; then
    die "archive contains a path outside its directory: $_archive"
  fi
  if tar -tvzf "$_archive" | grep -qE '^[lh]'; then
    die "archive contains symbolic or hard links: $_archive"
  fi
}

extract_root() {
  _tarball=$1 _dest=$2
  validate_archive "$_tarball"
  mkdir -p "$_dest"
  tar -xzf "$_tarball" -C "$_dest" || die "could not extract $_tarball"
  _version_file=$(find "$_dest" -type f -name VERSION | head -n 1)
  [ -n "$_version_file" ] || die "$_tarball contains no VERSION file"
  _root=${_version_file%/VERSION}
  require_tree "$_root"
  printf '%s\n' "$_root"
}

install_tui() {
  [ -f "$LIBDIR/tui/requirements.txt" ] || die "$LIBDIR/tui/requirements.txt is missing"
  rm -rf "$LIBDIR/.tui-venv"
  # uv needs neither python3-venv nor a system Python >= 3.11, so prefer it when present.
  if command -v uv >/dev/null 2>&1; then
    uv venv --quiet --python '>=3.11' "$LIBDIR/.tui-venv" \
      || { rm -rf "$LIBDIR/.tui-venv"; die "uv could not create a Python 3.11+ environment for the TUI"; }
    uv pip install --quiet --python "$LIBDIR/.tui-venv/bin/python" \
      --require-hashes -r "$LIBDIR/tui/requirements.txt" \
      || { rm -rf "$LIBDIR/.tui-venv"; die "could not install TUI dependencies (needs network access to PyPI)"; }
  else
    command -v python3 >/dev/null 2>&1 || die "--with-tui needs python3 (3.11 or newer) or uv"
    python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' \
      || die "--with-tui needs Python 3.11 or newer (or uv)"
    python3 -m venv "$LIBDIR/.tui-venv" \
      || { rm -rf "$LIBDIR/.tui-venv"; die "could not create a virtual environment for the TUI (on Debian/Ubuntu: apt install python3-venv, or install uv)"; }
    "$LIBDIR/.tui-venv/bin/python" -m pip install --disable-pip-version-check --no-input \
      --require-hashes -r "$LIBDIR/tui/requirements.txt" \
      || { rm -rf "$LIBDIR/.tui-venv"; die "could not install TUI dependencies (needs network access to PyPI)"; }
  fi
  cat >"$LIBDIR/bin/kit-tui" <<'LAUNCHER'
#!/bin/sh
SELF=$0
if command -v readlink >/dev/null 2>&1; then
  SELF=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
fi
ROOT=$(cd "$(dirname "$SELF")/.." && pwd)
PYTHONPATH="$ROOT/tui/src" exec "$ROOT/.tui-venv/bin/python" -m deploykit_tui "$@"
LAUNCHER
  chmod 0755 "$LIBDIR/bin/kit-tui"
  rm -f "$BIN_DIR/kit-tui"
  ln -s "$LIBDIR/bin/kit-tui" "$BIN_DIR/kit-tui"
  got_tui=$("$BIN_DIR/kit-tui" --version 2>/dev/null || true)
  case $got_tui in
    deploykit-tui*) ;;
    *) die "installed kit-tui failed its version check (got: '$got_tui')" ;;
  esac
}

latest_tag() {
  command -v curl >/dev/null 2>&1 || die "curl is required to download a release (or use --from)"
  _url=$(curl --proto '=https' --tlsv1.2 -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest") \
    || die "could not find the latest deploykit release; pass --version"
  _tag=${_url##*/}
  case $_tag in
    v[0-9]*) ;;
    *) die "could not read the latest release tag from $_url; pass --version" ;;
  esac
  printf '%s\n' "$_tag"
}

SRCDIR=
version=
if [ -n "$FROM" ]; then
  case $FROM in
    /*) ;;
    *) FROM=$(pwd)/$FROM ;;
  esac
  if [ -d "$FROM" ]; then
    SRCDIR=$FROM
    require_tree "$SRCDIR"
    version=$(cat "$SRCDIR/VERSION")
  elif [ -f "$FROM" ]; then
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/deploykit-install.XXXXXX")
    if [ -f "$FROM.sha256" ]; then
      verify_sha256 "$FROM" "$FROM.sha256"
    fi
    SRCDIR=$(extract_root "$FROM" "$WORK/extracted") || exit 1
    version=$(cat "$SRCDIR/VERSION")
  else
    die "not a file or directory: $FROM"
  fi
  if [ -n "$REQUESTED_VERSION" ] && [ "$REQUESTED_VERSION" != "$version" ]; then
    die "$FROM contains deploykit $version, not $REQUESTED_VERSION"
  fi
else
  command -v curl >/dev/null 2>&1 || die "curl is required to download a release (or use --from)"
  command -v tar >/dev/null 2>&1 || die "tar is required to unpack the release"
  if [ -n "$REQUESTED_VERSION" ]; then
    version=$REQUESTED_VERSION
    tag=v$version
  else
    tag=$(latest_tag) || exit 1
    version=${tag#v}
  fi
  asset=deploykit-$version.tar.gz
  base=${BASE_URL%/}
  url=$base/$tag/$asset
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/deploykit-install.XXXXXX")
  say "downloading $url"
  fetch_file "$url" "$WORK/$asset" || die "download failed: $url"
  fetch_file "$url.sha256" "$WORK/$asset.sha256" || die "checksum download failed: $url.sha256"
  verify_sha256 "$WORK/$asset" "$WORK/$asset.sha256"
  SRCDIR=$(extract_root "$WORK/$asset" "$WORK/extracted") || exit 1
  installed=$(cat "$SRCDIR/VERSION")
  [ "$installed" = "$version" ] || die "release asset $asset contains deploykit $installed, not $version"
fi

version=$(cat "$SRCDIR/VERSION")
case $version in
  ''|*[!0-9A-Za-z.+-]*) die "invalid VERSION in $SRCDIR: $version" ;;
esac

mkdir -p "$PREFIX/lib" "$BIN_DIR"
NEWDIR=$PREFIX/lib/.deploykit-new.$$
OLDDIR=$PREFIX/lib/.deploykit-old.$$
rm -rf "$NEWDIR" "$OLDDIR"
mkdir -p "$NEWDIR"

for item in deploykit.sh VERSION bin lib remote scripts README.md LICENSE install.sh; do
  [ -e "$SRCDIR/$item" ] || continue
  cp -pR "$SRCDIR/$item" "$NEWDIR/"
done
mkdir -p "$NEWDIR/tui/src/deploykit_tui"
cp -p "$SRCDIR/tui/pyproject.toml" "$SRCDIR/tui/requirements.txt" "$SRCDIR/tui/uv.lock" "$NEWDIR/tui/"
for _tui_file in "$SRCDIR"/tui/src/deploykit_tui/*.py; do
  cp -p "$_tui_file" "$NEWDIR/tui/src/deploykit_tui/"
done
chmod 0755 "$NEWDIR/bin/kit" "$NEWDIR/remote/remote.sh" "$NEWDIR/scripts/install-deps.sh"
chmod -R go-w "$NEWDIR"
find "$NEWDIR" -type f \( -perm -4000 -o -perm -2000 \) -exec chmod u-s,g-s {} +

if [ -e "$LIBDIR" ] || [ -L "$LIBDIR" ]; then
  mv "$LIBDIR" "$OLDDIR"
fi
if ! mv "$NEWDIR" "$LIBDIR"; then
  [ ! -e "$OLDDIR" ] || mv "$OLDDIR" "$LIBDIR"
  die "could not install into $LIBDIR"
fi
rm -rf "$OLDDIR"

rm -f "$BIN_DIR/kit"
ln -s "$LIBDIR/bin/kit" "$BIN_DIR/kit"

got=$("$BIN_DIR/kit" version 2>/dev/null || true)
[ "$got" = "deploykit $version" ] || die "installed kit failed its version check (got: '$got')"

if [ "$WITH_TUI" -eq 1 ]; then
  install_tui
fi

if [ "$WITH_DEPS" -eq 1 ]; then
  "$LIBDIR/scripts/install-deps.sh" "$BIN_DIR" \
    || die "deploykit $version is installed, but installing yq and sops failed"
fi

say "installed deploykit $version"
say "  library: $LIBDIR/deploykit.sh"
say "  command: $BIN_DIR/kit -> $LIBDIR/bin/kit"
if [ "$WITH_TUI" -eq 1 ]; then
  say "  tui:     $BIN_DIR/kit-tui -> $LIBDIR/bin/kit-tui"
elif ! command -v kit-tui >/dev/null 2>&1; then
  say "  terminal UI: rerun with --with-tui to install kit-tui"
fi

case :${PATH:-}: in
  *":$BIN_DIR:"*) ;;
  *) say "add $BIN_DIR to PATH: export PATH=\"$BIN_DIR:\$PATH\"" ;;
esac

if ! command -v yq >/dev/null 2>&1 || ! command -v sops >/dev/null 2>&1; then
  if [ "$WITH_DEPS" -eq 0 ]; then
    say "yq and sops are needed by kit commands; install the pinned versions with:"
    say "  \"$LIBDIR/scripts/install-deps.sh\" \"$BIN_DIR\""
  fi
fi
if ! command -v age >/dev/null 2>&1 && [ "$WITH_DEPS" -eq 0 ]; then
  say "age is needed to create keys: install it with apt install age or brew install age"
fi
