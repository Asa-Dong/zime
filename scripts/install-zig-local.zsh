#!/usr/bin/env zsh
set -euo pipefail

root=${0:A:h:h}
zig_dir="$root/.zig"
version="0.16.0"
archive="zig-x86_64-linux-${version}.tar.xz"
url="https://ziglang.org/download/${version}/${archive}"

mkdir -p "$zig_dir"
cd "$zig_dir"

if [[ ! -x "$zig_dir/zig-x86_64-linux-${version}/zig" ]]; then
  curl -L "$url" -o "$archive"
  tar -xf "$archive"
fi

print "$zig_dir/zig-x86_64-linux-${version}/zig"
print "Add this to PATH for this shell:"
print "  export PATH=\"$zig_dir/zig-x86_64-linux-${version}:\$PATH\""
