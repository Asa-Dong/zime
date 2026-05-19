#!/usr/bin/env zsh
set -euo pipefail

root=${0:A:h:h}
cd "$root"

usage() {
  cat <<'EOF'
usage: scripts/uninstall.zsh [options]

Options:
      --yes                 Do not prompt before removing files
      --keep-rime           Keep ~/.config/zime/rime and other Zime config
      --keep-voice-data     Keep ~/.local/share/zime voice models and sherpa files
      --keep-project-cache  Keep the project-local .deps/voice cache
  -h, --help                Show this help

This removes Zime user/system components, user service files, models, and user
config/cache. It does not uninstall apt/system dependencies.
EOF
}

assume_yes=0
keep_rime=0
keep_voice_data=0
keep_project_cache=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes|-y)
      assume_yes=1
      shift
      ;;
    --keep-rime)
      keep_rime=1
      shift
      ;;
    --keep-voice-data)
      keep_voice_data=1
      shift
      ;;
    --keep-project-cache)
      keep_project_cache=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      print -u2 "unknown option: $1"
      usage >&2
      exit 2
      ;;
  esac
done

data_home=${XDG_DATA_HOME:-$HOME/.local/share}
config_home=${XDG_CONFIG_HOME:-$HOME/.config}
cache_home=${XDG_CACHE_HOME:-$HOME/.cache}

user_component="$data_home/ibus/component/zime.xml"
system_component="/usr/share/ibus/component/zime.xml"
service_file="$config_home/systemd/user/zime-voice.service"
project_voice_cache="$root/.deps/voice"
zime_config="$config_home/zime"
zime_cache="$cache_home/zime"
zime_data="$data_home/zime"

print "This will remove Zime components and user data:"
print "  user IBus component: $user_component"
print "  system IBus component: $system_component"
print "  user systemd service: $service_file"
if [[ "$keep_rime" -eq 0 ]]; then
  print "  Zime config: $zime_config"
  print "  Zime cache: $zime_cache"
fi
if [[ "$keep_voice_data" -eq 0 ]]; then
  print "  Zime data/models: $zime_data"
fi
if [[ "$keep_project_cache" -eq 0 ]]; then
  print "  project voice cache: $project_voice_cache"
fi
print "System packages installed through apt will not be removed."

if [[ "$assume_yes" -eq 0 ]]; then
  printf "Continue? [y/N] "
  read -r answer
  case "$answer" in
    y|Y|yes|YES)
      ;;
    *)
      print "aborted"
      exit 0
      ;;
  esac
fi

remove_path() {
  local path=$1
  if [[ -e "$path" || -L "$path" ]]; then
    print "removing $path"
    rm -rf -- "$path"
  fi
}

print "stopping user voice service..."
systemctl --user disable --now zime-voice.service >/dev/null 2>&1 || true
remove_path "$service_file"
systemctl --user daemon-reload >/dev/null 2>&1 || true

remove_path "$user_component"
if [[ -e "$system_component" || -L "$system_component" ]]; then
  print "removing $system_component"
  sudo rm -f -- "$system_component"
fi

if [[ "$keep_rime" -eq 0 ]]; then
  remove_path "$zime_config"
  remove_path "$zime_cache"
fi

if [[ "$keep_voice_data" -eq 0 ]]; then
  remove_path "$zime_data"
fi

if [[ "$keep_project_cache" -eq 0 ]]; then
  remove_path "$project_voice_cache"
fi

print "refreshing IBus cache..."
if [[ -x /usr/bin/ibus || -x /bin/ibus ]] || command -v ibus >/dev/null 2>&1; then
  sudo ibus write-cache --system >/dev/null 2>&1 || true
  ibus write-cache >/dev/null 2>&1 || true
  ibus restart >/dev/null 2>&1 || true
fi

print "Zime uninstall complete."
print "If GNOME still lists Zime, remove it from Settings -> Keyboard -> Input Sources or reset input sources manually."
