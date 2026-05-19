#!/usr/bin/env zsh
set -euo pipefail

root=${0:A:h:h}
cd "$root"

"$root/scripts/build.zsh"

export G_MESSAGES_DEBUG=all
export ZIME_RIME_LOG_DIR=${ZIME_RIME_LOG_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/zime/rime-logs}
mkdir -p "$ZIME_RIME_LOG_DIR"

ibus restart || true
sleep 1

print "Running Zime in foreground. Logs: $ZIME_RIME_LOG_DIR"
exec "$root/zig-out/bin/zime-ibus" --ibus
