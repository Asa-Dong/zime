#!/usr/bin/env zsh
set -euo pipefail

root=${0:A:h:h}
rime_dir=${ZIME_RIME_USER_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/zime/rime}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$rime_dir"

curl -L "https://github.com/iDvel/rime-ice/archive/refs/heads/main.tar.gz" -o "$tmp/rime-ice.tar.gz"
tar -xf "$tmp/rime-ice.tar.gz" -C "$tmp"
cp -a "$tmp/rime-ice-main/." "$rime_dir/"
cp "$root/rime/default.custom.yaml" "$rime_dir/default.custom.yaml"

print "installed rime-ice into $rime_dir"
print "Restart Zime or run scripts/debug.zsh to let librime deploy the schema."
