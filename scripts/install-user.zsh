#!/usr/bin/env zsh
set -euo pipefail

root=${0:A:h:h}
cd "$root"

"$root/scripts/build.zsh"

mode=${1:---system-component}
exec_path="$root/zig-out/bin/zime-ibus"
icon_path="$root/assets/zime.svg"

render_component() {
  local target=$1
  sed \
    -e "s#@EXEC@#$exec_path#g" \
    -e "s#@ICON@#$icon_path#g" \
    "$root/share/ibus/component/zime.xml.in" > "$target"
}

case "$mode" in
  --system-component|--system)
    component_file="/usr/share/ibus/component/zime.xml"
    tmp_component=$(mktemp /tmp/zime-component.XXXXXX.xml)
    trap 'rm -f "$tmp_component"' EXIT
    render_component "$tmp_component"
    sudo install -Dm0644 "$tmp_component" "$component_file"
    sudo ibus write-cache --system
    ibus write-cache
    ;;
  --user-component|--user)
    data_home=${XDG_DATA_HOME:-$HOME/.local/share}
    component_dir="$data_home/ibus/component"
    component_file="$component_dir/zime.xml"
    mkdir -p "$component_dir"
    render_component "$component_file"
    ibus write-cache
    ;;
  *)
    print -u2 "usage: $0 [--system-component|--user-component]"
    exit 2
    ;;
esac

print "installed IBus component: $component_file"
if pgrep -x fcitx5 >/dev/null 2>&1; then
  print -u2 "warning: fcitx5 is running. GNOME/Wayland should use either IBus or Fcitx5, not both."
  print -u2 "warning: stop fcitx5 and disable kimpanel/autostart if Zime disappears from GNOME Input Sources."
fi
print "Restarting ibus-daemon if this shell can access the desktop bus..."
ibus restart || true
print "Now add 'Zime Pinyin' in GNOME Settings -> Keyboard -> Input Sources."
