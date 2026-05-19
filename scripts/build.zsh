#!/usr/bin/env zsh
set -euo pipefail

root=${0:A:h:h}
cd "$root"

if ! command -v zig >/dev/null 2>&1; then
  if [[ -x "$root/.zig/zig-x86_64-linux-0.16.0/zig" ]]; then
    export PATH="$root/.zig/zig-x86_64-linux-0.16.0:$PATH"
  fi
fi

export ZIG_GLOBAL_CACHE_DIR=${ZIG_GLOBAL_CACHE_DIR:-"$root/.zig-global-cache"}
mkdir -p "$ZIG_GLOBAL_CACHE_DIR"

"$root/scripts/check-deps.zsh"
zig build
