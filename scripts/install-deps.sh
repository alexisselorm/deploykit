#!/usr/bin/env bash
# Installs the pinned yq and sops the kit is tested against. With --dev, also age, shellcheck
# and bats for working on the kit itself (Linux x86_64 only). Otherwise age, for creating keys,
# comes from your package manager: apt install age / brew install age.
set -euo pipefail

DEV=0
if [[ ${1:-} == --dev ]]; then DEV=1; shift; fi
DEST=${1:-$HOME/.local/bin}

YQ_VERSION=v4.54.1
SOPS_VERSION=v3.13.3
AGE_VERSION=v1.3.2
SHELLCHECK_VERSION=v0.11.0
BATS_VERSION=v1.14.0
PARALLEL_VERSION=20260922

case $(uname -sm) in
  "Linux x86_64")
    ARCH=amd64
    YQ_SHA256=8e34fc298390875de416e6a4afcb8cabeceb25d9aa8506c1a2f9353cf702ea5f
    SOPS_SHA256=e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b
    ;;
  "Linux aarch64")
    ARCH=arm64
    YQ_SHA256=189088da0c6429ec5178dfaab1a114805f6cab0b61b165ab236efedf1d57a71b
    SOPS_SHA256=53b0abacd38ef1b12a66d6c100956691b9cefce018d91f81e73ddf7438b94d77
    ;;
  *) echo "unsupported platform: $(uname -sm); install yq $YQ_VERSION and sops $SOPS_VERSION yourself" >&2; exit 1 ;;
esac

download() {
  local url=$1 sha=$2 name=$3 tmp
  tmp=$(mktemp)
  curl -fsSL -o "$tmp" "$url"
  echo "$sha  $tmp" | sha256sum -c --quiet - || { rm -f "$tmp"; echo "checksum mismatch for $name" >&2; exit 1; }
  printf '%s' "$tmp"
}

fetch() {
  local tmp
  tmp=$(download "$@")
  install -m 0755 "$tmp" "$DEST/$3"
  rm -f "$tmp"
}

mkdir -p "$DEST"
fetch "https://github.com/mikefarah/yq/releases/download/$YQ_VERSION/yq_linux_$ARCH" "$YQ_SHA256" yq
fetch "https://github.com/getsops/sops/releases/download/$SOPS_VERSION/sops-$SOPS_VERSION.linux.$ARCH" "$SOPS_SHA256" sops
echo "installed yq $YQ_VERSION and sops $SOPS_VERSION into $DEST"

((DEV)) || exit 0
[[ $ARCH == amd64 ]] || { echo "--dev supports Linux x86_64 only" >&2; exit 1; }

tmp=$(download "https://github.com/FiloSottile/age/releases/download/$AGE_VERSION/age-$AGE_VERSION-linux-amd64.tar.gz" \
  cbe24006683f8eb669266162894b9a522a1af52f2665fbc63a4bb032ed26ac10 age)
tar -xzf "$tmp" -C "$DEST" --strip-components=1 age/age age/age-keygen
rm -f "$tmp"

tmp=$(download "https://github.com/koalaman/shellcheck/releases/download/$SHELLCHECK_VERSION/shellcheck-$SHELLCHECK_VERSION.linux.x86_64.tar.xz" \
  8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198 shellcheck)
tar -xJf "$tmp" -C "$DEST" --strip-components=1 "shellcheck-$SHELLCHECK_VERSION/shellcheck"
rm -f "$tmp"

# bats publishes only GitHub's source archive, so this checksum was taken from that archive.
tmp=$(download "https://github.com/bats-core/bats-core/archive/refs/tags/$BATS_VERSION.tar.gz" \
  bb537b70b15b732f6d8827dd6578e3d8ce166636ce1f18ea9a074184fcce9177 bats)
rm -rf "$DEST/bats-core"
mkdir -p "$DEST/bats-core"
tar -xzf "$tmp" -C "$DEST/bats-core" --strip-components=1
rm -f "$tmp"
ln -sf bats-core/bin/bats "$DEST/bats"

# bats --jobs needs GNU parallel. Checksum of the release whose GPG signature by Ole Tange
# (CDA0 1A42 08C4 F745 0610 7E7B D1AB 4516 8888 8888) was verified when it was pinned.
tmp=$(download "https://ftp.gnu.org/gnu/parallel/parallel-$PARALLEL_VERSION.tar.bz2" \
  54837e9e8c16134a3c2e95f91c5fe2f7893d4cc89f252b26735713ceca866387 parallel)
tar -xjf "$tmp" -C "$DEST" --strip-components=2 "parallel-$PARALLEL_VERSION/src/parallel"
rm -f "$tmp"

echo "installed age $AGE_VERSION, shellcheck $SHELLCHECK_VERSION, bats $BATS_VERSION and parallel $PARALLEL_VERSION into $DEST"
