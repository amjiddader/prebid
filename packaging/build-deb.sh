#!/usr/bin/env bash
# Builds one .deb from an already compiled binary.
# Usage: build-deb.sh --pkg prebid-server|prebid-cache --version 4.11.1-1 --arch amd64 \
#                     --binary PATH [--static DIR] [--out DIR]
set -Eeuo pipefail

PKG="" VERSION="" ARCH="" BINARY="" STATIC="" OUT="debs"
while [ $# -gt 0 ]; do
  case "$1" in
    --pkg) PKG="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --binary) BINARY="$2"; shift 2 ;;
    --static) STATIC="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

case "$PKG" in prebid-server|prebid-cache) ;; *) echo "--pkg must be prebid-server or prebid-cache" >&2; exit 2 ;; esac
[[ "$VERSION" =~ ^[0-9][A-Za-z0-9.+~-]*$ ]] || { echo "bad --version: $VERSION" >&2; exit 2; }
case "$ARCH" in amd64|arm64) ;; *) echo "--arch must be amd64 or arm64" >&2; exit 2 ;; esac
[ -f "$BINARY" ] || { echo "binary not found: $BINARY" >&2; exit 2; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/$PKG"
ROOT="$(mktemp -d)"; trap 'rm -rf "$ROOT"' EXIT

install -D -m 0755 "$BINARY" "$ROOT/usr/bin/$PKG"
install -D -m 0644 "$SRC/$PKG.service" "$ROOT/lib/systemd/system/$PKG.service"

if [ "$PKG" = "prebid-server" ]; then
  [ -d "$STATIC/bidder-info" ] && [ -d "$STATIC/bidder-params" ] \
    || { echo "--static must point to prebid-server's static/ dir (bidder-info, bidder-params)" >&2; exit 2; }
  mkdir -p "$ROOT/usr/share/prebid-server"
  cp -a "$STATIC" "$ROOT/usr/share/prebid-server/static"
  # Config is found via the working directory; the real file is installed by setup.sh.
  ln -s /etc/prebid-server/pbs.yaml "$ROOT/usr/share/prebid-server/pbs.yaml"
fi

# Normalize modes regardless of the builder's umask (dpkg-deb rejects odd DEBIAN perms and keeps tree modes).
chmod -R u=rwX,go=rX "$ROOT"
mkdir -p "$ROOT/DEBIAN"
chmod 755 "$ROOT/DEBIAN"
sed -e "s/@VERSION@/$VERSION/" -e "s/@ARCH@/$ARCH/" "$SRC/control.in" > "$ROOT/DEBIAN/control"
for s in postinst prerm postrm; do install -m 0755 "$SRC/$s" "$ROOT/DEBIAN/$s"; done

mkdir -p "$OUT"
dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$OUT/${PKG}_${VERSION}_${ARCH}.deb" >/dev/null
echo "built $OUT/${PKG}_${VERSION}_${ARCH}.deb"
