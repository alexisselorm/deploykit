#!/usr/bin/env bash
# Installs the pinned yq and sops the kit is tested against. age (for creating keys) comes
# from your package manager: apt install age / brew install age.
set -euo pipefail

DEST=${1:-$HOME/.local/bin}

YQ_VERSION=v4.54.1
SOPS_VERSION=v3.13.3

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

fetch() {
  local url=$1 sha=$2 name=$3 tmp
  tmp=$(mktemp)
  curl -fsSL -o "$tmp" "$url"
  echo "$sha  $tmp" | sha256sum -c --quiet - || { rm -f "$tmp"; echo "checksum mismatch for $name" >&2; exit 1; }
  install -m 0755 "$tmp" "$DEST/$name"
  rm -f "$tmp"
}

mkdir -p "$DEST"
fetch "https://github.com/mikefarah/yq/releases/download/$YQ_VERSION/yq_linux_$ARCH" "$YQ_SHA256" yq
fetch "https://github.com/getsops/sops/releases/download/$SOPS_VERSION/sops-$SOPS_VERSION.linux.$ARCH" "$SOPS_SHA256" sops
echo "installed yq $YQ_VERSION and sops $SOPS_VERSION into $DEST"
