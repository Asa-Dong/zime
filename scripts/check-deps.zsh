#!/usr/bin/env zsh
set -euo pipefail

missing=0

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    print -u2 "missing command: $1"
    missing=1
  fi
}

need_pkg() {
  if ! pkg-config --exists "$1"; then
    print -u2 "missing pkg-config package: $1"
    missing=1
  fi
}

need_cmd zig
need_cmd ibus
need_cmd ibus-daemon
need_cmd curl
need_cmd tar
need_cmd pkg-config

need_pkg ibus-1.0
need_pkg gio-2.0
need_pkg glib-2.0
need_pkg gobject-2.0
need_pkg rime

if (( missing )); then
  cat <<'EOF' >&2

Debian 13 dependency hint:
  sudo apt-get install libibus-1.0-dev librime-dev librime-data \
    librime-plugin-lua librime-plugin-octagram librime-plugin-charcode \
    pkg-config curl tar

Zig is not packaged in this Debian snapshot. Install Zig 0.16.0 from:
  https://ziglang.org/download/0.16.0/

EOF
  exit 1
fi

print "all dependencies look present"
