#!/usr/bin/env zsh
set -euo pipefail

root=${0:A:h:h}
cd "$root"

source "$root/scripts/voice-models.zsh"

usage() {
  cat <<'EOF'
usage: scripts/package-release.zsh [options]

Options:
  -m, --model MODEL       ASR model to bundle: sense-voice, fire-red-ctc, fire-red-aed, funasr-nano, qwen3-asr
      --language LANG     Language hint: zh, en, ja, ko, yue, auto
      --punct VALUE       Punctuation: auto, on, off, 1, 0, true, false
      --with-punct        Bundle and enable punctuation restoration
      --no-punct          Do not bundle punctuation restoration
      --with-correction   Enable built-in Ollama text correction in the bundled service
      --no-correction     Disable Ollama text correction
      --correction-timeout-ms MS
                          Ollama correction timeout, default: 8000
      --correction-prompt TEXT
                          Ollama correction prompt template; use {input} as the text placeholder
      --correction-debug  Log correction input/output to journald
      --no-correction-debug
                          Do not log correction input/output
  -o, --output-dir DIR    Output directory, default: dist
      --name NAME         Package directory/archive base name
      --optimize MODE     Zig optimize mode, default: ReleaseSafe
      --skip-build        Reuse existing zig-out/bin binaries
      --list-models       Print supported model names
  -h, --help              Show this help

The release bundle includes only runtime binaries, sherpa-onnx shared libraries,
voice model files, and a self-contained deployment script.
Downloads are cached under ${ZIME_VOICE_CACHE_DIR:-.deps/voice} before bundling.
Use literal \n in ZIME_VOICE_CORRECTION_PROMPT for newlines.
EOF
}

model_arg=""
language_arg=""
punct_arg=""
correction_enabled_arg=""
correction_timeout_ms_arg=""
correction_prompt_arg=""
correction_debug_arg=""
output_dir="$root/dist"
package_name=""
optimize="ReleaseSafe"
skip_build=0
release_version=$(<"$root/VERSION")

while [[ $# -gt 0 ]]; do
  case "$1" in
    -m|--model)
      if [[ $# -lt 2 ]]; then
        print -u2 "missing value for $1"
        exit 2
      fi
      model_arg=$2
      shift 2
      ;;
    --model=*)
      model_arg=${1#*=}
      shift
      ;;
    --language)
      if [[ $# -lt 2 ]]; then
        print -u2 "missing value for $1"
        exit 2
      fi
      language_arg=$2
      shift 2
      ;;
    --language=*)
      language_arg=${1#*=}
      shift
      ;;
    --punct|--punctuation)
      if [[ $# -lt 2 ]]; then
        print -u2 "missing value for $1"
        exit 2
      fi
      punct_arg=$2
      shift 2
      ;;
    --punct=*|--punctuation=*)
      punct_arg=${1#*=}
      shift
      ;;
    --with-punct)
      punct_arg=1
      shift
      ;;
    --no-punct)
      punct_arg=0
      shift
      ;;
    --with-correction)
      correction_enabled_arg=1
      shift
      ;;
    --no-correction)
      correction_enabled_arg=0
      shift
      ;;
    --correction-timeout-ms)
      if [[ $# -lt 2 ]]; then
        print -u2 "missing value for $1"
        exit 2
      fi
      correction_timeout_ms_arg=$2
      shift 2
      ;;
    --correction-timeout-ms=*)
      correction_timeout_ms_arg=${1#*=}
      shift
      ;;
    --correction-prompt)
      if [[ $# -lt 2 ]]; then
        print -u2 "missing value for $1"
        exit 2
      fi
      correction_prompt_arg=$2
      shift 2
      ;;
    --correction-prompt=*)
      correction_prompt_arg=${1#*=}
      shift
      ;;
    --correction-debug)
      correction_debug_arg=1
      shift
      ;;
    --no-correction-debug)
      correction_debug_arg=0
      shift
      ;;
    -o|--output-dir)
      if [[ $# -lt 2 ]]; then
        print -u2 "missing value for $1"
        exit 2
      fi
      output_dir=$2
      shift 2
      ;;
    --output-dir=*)
      output_dir=${1#*=}
      shift
      ;;
    --name)
      if [[ $# -lt 2 ]]; then
        print -u2 "missing value for $1"
        exit 2
      fi
      package_name=$2
      shift 2
      ;;
    --name=*)
      package_name=${1#*=}
      shift
      ;;
    --optimize)
      if [[ $# -lt 2 ]]; then
        print -u2 "missing value for $1"
        exit 2
      fi
      optimize=$2
      shift 2
      ;;
    --optimize=*)
      optimize=${1#*=}
      shift
      ;;
    --skip-build)
      skip_build=1
      shift
      ;;
    --list-models)
      zime_voice_supported_models
      exit 0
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

if ! command -v zig >/dev/null 2>&1; then
  if [[ -x "$root/.zig/zig-x86_64-linux-0.16.0/zig" ]]; then
    export PATH="$root/.zig/zig-x86_64-linux-0.16.0:$PATH"
  fi
fi

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    print -u2 "missing command: $1"
    return 1
  fi
}

need_cmd curl
need_cmd tar
need_cmd zig

escape_double_quoted() {
  local value=$1
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//\$/\\$}
  value=${value//\`/\\\`}
  print -r -- "$value"
}

data_home=${XDG_DATA_HOME:-$HOME/.local/share}
voice_home="$data_home/zime/voice"
models_dir="$voice_home/models"
cache_dir=$(zime_voice_cache_dir "$root")
sherpa_version=${SHERPA_ONNX_VERSION:-v1.13.0}
sherpa_archive="sherpa-onnx-${sherpa_version}-linux-x64-shared-lib.tar.bz2"
sherpa_url=${SHERPA_ONNX_URL:-"https://github.com/k2-fsa/sherpa-onnx/releases/download/${sherpa_version}/${sherpa_archive}"}

model_type=${model_arg:-${ZIME_VOICE_MODEL_TYPE:-sense-voice}}
if ! zime_voice_model_info "$model_type"; then
  print -u2 "unsupported voice model: $model_type"
  print -u2 "supported values: sense-voice, fire-red-ctc, fire-red-aed, funasr-nano, qwen3-asr"
  exit 1
fi
model_type=$zime_voice_model_type
model_label=$zime_voice_model_label
model_name=$zime_voice_model_name
required_model_files=("${zime_voice_required_model_files[@]}")
model_archive="${model_name}.tar.bz2"
model_url=${ZIME_VOICE_MODEL_URL:-"https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/${model_archive}"}

punct_model_name=$zime_voice_punct_model_name
punct_model_archive="${punct_model_name}.tar.bz2"
punct_model_url=${ZIME_VOICE_PUNCT_MODEL_URL:-"https://github.com/k2-fsa/sherpa-onnx/releases/download/punctuation-models/${punct_model_archive}"}
voice_language=${language_arg:-${ZIME_VOICE_LANGUAGE:-auto}}
case "$voice_language" in
  zh|en|ja|ko|yue|auto)
    ;;
  *)
    print -u2 "unsupported ZIME_VOICE_LANGUAGE: $voice_language"
    print -u2 "supported values: zh, en, ja, ko, yue, auto"
    exit 1
    ;;
esac
if [[ "$model_type" == "funasr-nano" ]]; then
  case "$voice_language" in
    zh|en|ja|auto)
      ;;
    *)
      print -u2 "unsupported language for funasr-nano: $voice_language"
      print -u2 "supported values: zh, en, ja, auto"
      exit 1
      ;;
  esac
fi
punct_enabled=${punct_arg:-${ZIME_VOICE_ENABLE_PUNCT:-auto}}
if [[ "$punct_enabled" == "auto" ]]; then
  punct_enabled=$(zime_voice_default_punct_enabled "$model_type")
elif ! punct_enabled=$(zime_voice_normalize_punct_enabled "$punct_enabled"); then
  print -u2 "unsupported punctuation value: ${punct_arg:-${ZIME_VOICE_ENABLE_PUNCT:-}}"
  print -u2 "supported values: auto, 1, 0, true, false, yes, no, on, off"
  exit 1
fi
if [[ -n "$correction_enabled_arg" ]]; then
  correction_enabled=$correction_enabled_arg
elif [[ -n "${ZIME_VOICE_ENABLE_CORRECTION:-}" ]]; then
  correction_enabled=$ZIME_VOICE_ENABLE_CORRECTION
else
  correction_enabled=0
fi
if ! correction_enabled=$(zime_voice_normalize_punct_enabled "$correction_enabled"); then
  print -u2 "unsupported correction value: ${correction_enabled_arg:-${ZIME_VOICE_ENABLE_CORRECTION:-}}"
  print -u2 "supported values: 1, 0, true, false, yes, no, on, off"
  exit 1
fi
correction_timeout_ms=${correction_timeout_ms_arg:-${ZIME_VOICE_CORRECTION_TIMEOUT_MS:-8000}}
if [[ ! "$correction_timeout_ms" == <-> || "$correction_timeout_ms" -lt 1 ]]; then
  print -u2 "unsupported correction timeout: $correction_timeout_ms"
  exit 1
fi
correction_debug=${correction_debug_arg:-${ZIME_VOICE_CORRECTION_DEBUG:-0}}
if ! correction_debug=$(zime_voice_normalize_punct_enabled "$correction_debug"); then
  print -u2 "unsupported correction debug value: ${correction_debug_arg:-${ZIME_VOICE_CORRECTION_DEBUG:-}}"
  print -u2 "supported values: 1, 0, true, false, yes, no, on, off"
  exit 1
fi
correction_ollama_host=${ZIME_VOICE_CORRECTION_OLLAMA_HOST:-${OLLAMA_HOST:-http://127.0.0.1:11434}}
correction_ollama_model=${ZIME_VOICE_CORRECTION_OLLAMA_MODEL:-qwen3:4b-instruct-2507-q4_K_M}
correction_ollama_keepalive=${ZIME_VOICE_CORRECTION_OLLAMA_KEEPALIVE:-30m}
correction_ollama_num_predict=${ZIME_VOICE_CORRECTION_OLLAMA_NUM_PREDICT:-64}
correction_prompt=${correction_prompt_arg:-${ZIME_VOICE_CORRECTION_PROMPT:-}}
if [[ ! "$correction_ollama_num_predict" == <-> || "$correction_ollama_num_predict" -lt 1 ]]; then
  print -u2 "unsupported correction num_predict: $correction_ollama_num_predict"
  exit 1
fi
if [[ "$correction_prompt" == *$'\n'* || "$correction_prompt" == *$'\r'* ]]; then
  print -u2 "correction prompt must be one line; use literal \\n for newlines"
  exit 1
fi
correction_ollama_host_dq=$(escape_double_quoted "$correction_ollama_host")
correction_ollama_model_dq=$(escape_double_quoted "$correction_ollama_model")
correction_ollama_keepalive_dq=$(escape_double_quoted "$correction_ollama_keepalive")
correction_prompt_dq=$(escape_double_quoted "$correction_prompt")

mkdir -p "$cache_dir"

installed_sherpa_seed=""
installed_sherpa_lib=$(find "$voice_home" -path '*/lib/libsherpa-onnx-c-api.so' -print -quit 2>/dev/null || true)
if [[ -n "$installed_sherpa_lib" ]]; then
  installed_sherpa_seed=${installed_sherpa_lib:h:h}
fi

cached_sherpa_root=$(zime_voice_cache_sherpa \
  "$cache_dir" \
  "$sherpa_version" \
  "$sherpa_archive" \
  "$sherpa_url" \
  "${SHERPA_ONNX_ROOT:-}" \
  "$installed_sherpa_seed")

header_path="$cached_sherpa_root/include/sherpa-onnx/c-api/c-api.h"
if [[ ! -f "$header_path" ]]; then
  print "installing sherpa-onnx C API header into project cache..."
  mkdir -p "${header_path:h}"
  curl -fL \
    "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/${sherpa_version}/sherpa-onnx/c-api/c-api.h" \
    -o "$header_path"
fi

cached_model_dir=$(zime_voice_cache_model \
  "$cache_dir" \
  "$model_label" \
  "$model_name" \
  "$model_archive" \
  "$model_url" \
  "$models_dir/$model_name" \
  "${required_model_files[@]}")

if [[ "$punct_enabled" -eq 1 ]]; then
  cached_punct_model_dir=$(zime_voice_cache_model \
    "$cache_dir" \
    "punctuation" \
    "$punct_model_name" \
    "$punct_model_archive" \
    "$punct_model_url" \
    "$models_dir/$punct_model_name" \
    model.int8.onnx)
fi

export SHERPA_ONNX_ROOT=$cached_sherpa_root

if [[ "$skip_build" -eq 0 ]]; then
  export ZIG_GLOBAL_CACHE_DIR=${ZIG_GLOBAL_CACHE_DIR:-"$root/.zig-global-cache"}
  mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
  print "building release binaries with SHERPA_ONNX_ROOT=$SHERPA_ONNX_ROOT"
  zig build -Dvoice=true -Dportable-rpath=true -Doptimize="$optimize"
fi

if [[ ! -x "$root/zig-out/bin/zime-ibus" || ! -x "$root/zig-out/bin/zime-voice" ]]; then
  print -u2 "missing zig-out binaries; run without --skip-build first"
  exit 1
fi

release_date=$(date +%Y%m%d)
if [[ -z "$package_name" ]]; then
  package_name="zime-${release_version}-${release_date}-${model_type}-linux-x86_64"
fi

output_dir=${output_dir:A}
staging="$output_dir/.staging-$package_name"
bundle="$staging/$package_name"
archive="$output_dir/${package_name}.tar.gz"

rm -rf "$staging" "$archive"
mkdir -p \
  "$bundle/bin" \
  "$bundle/lib" \
  "$bundle/models"

copy_model_files() {
  local src=$1
  local dst=$2
  shift 2
  local rel

  mkdir -p "$dst"
  for rel in "$@"; do
    mkdir -p "$dst/${rel:h}"
    cp -a "$src/$rel" "$dst/$rel"
  done
}

cp -a "$root/zig-out/bin/zime-ibus" "$bundle/bin/"
cp -a "$root/zig-out/bin/zime-voice" "$bundle/bin/"
mkdir -p "$bundle/lib/sherpa-onnx"
cp -a "$cached_sherpa_root/lib" "$bundle/lib/sherpa-onnx/"
copy_model_files "$cached_model_dir" "$bundle/models/$model_name" "${required_model_files[@]}"
if [[ "$punct_enabled" -eq 1 ]]; then
  copy_model_files "$cached_punct_model_dir" "$bundle/models/$punct_model_name" model.int8.onnx
fi

cat > "$bundle/install-bundle.zsh" <<EOF
#!/usr/bin/env zsh
set -euo pipefail

bundle=\${0:A:h}
data_home=\${XDG_DATA_HOME:-\$HOME/.local/share}
config_home=\${XDG_CONFIG_HOME:-\$HOME/.config}
component_dir="\$data_home/ibus/component"
systemd_user_dir="\$config_home/systemd/user"
release_version="$release_version"
model_type="$model_type"
voice_language="$voice_language"
model_name="$model_name"
punct_enabled="$punct_enabled"
punct_model_name="$punct_model_name"
correction_enabled="$correction_enabled"
correction_timeout_ms="$correction_timeout_ms"
correction_debug="$correction_debug"
correction_prompt="$correction_prompt_dq"
correction_ollama_host="$correction_ollama_host_dq"
correction_ollama_model="$correction_ollama_model_dq"
correction_ollama_keepalive="$correction_ollama_keepalive_dq"
correction_ollama_num_predict="$correction_ollama_num_predict"

if ! command -v pw-record >/dev/null 2>&1; then
  print -u2 "warning: pw-record is missing; install pipewire-bin before using voice input."
fi

mkdir -p "\$component_dir" "\$systemd_user_dir"

cat > "\$component_dir/zime.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<component>
  <name>im.zime.Zime</name>
  <description>Zime personal Rime frontend</description>
  <exec>\$bundle/bin/zime-ibus --ibus</exec>
  <version>\$release_version</version>
  <author>asa</author>
  <license>MIT</license>
  <homepage>https://github.com/rime/librime</homepage>
  <textdomain>zime</textdomain>
  <engines>
    <engine>
      <name>zime</name>
      <longname>Zime Pinyin</longname>
      <description>Zig IBus frontend powered by Rime</description>
      <language>zh_CN</language>
      <license>MIT</license>
      <author>asa</author>
      <icon>input-keyboard-symbolic</icon>
      <layout>default</layout>
      <layout_variant></layout_variant>
      <layout_option></layout_option>
      <hotkeys></hotkeys>
      <setup></setup>
      <version>\$release_version</version>
      <textdomain>zime</textdomain>
      <icon_prop_key></icon_prop_key>
      <rank>100</rank>
      <symbol>中</symbol>
    </engine>
  </engines>
</component>
XML

cat > "\$systemd_user_dir/zime-voice.service" <<SERVICE
[Unit]
Description=Zime local voice input service
After=graphical-session.target

[Service]
Type=simple
Environment=SHERPA_ONNX_ROOT=\$bundle/lib/sherpa-onnx
Environment=ZIME_VOICE_MODEL_TYPE=\$model_type
Environment=ZIME_VOICE_MODEL_DIR=\$bundle/models/\$model_name
Environment=ZIME_VOICE_ENABLE_PUNCT=\$punct_enabled
Environment=ZIME_VOICE_PUNCT_MODEL_DIR=\$bundle/models/\$punct_model_name
Environment=ZIME_VOICE_LANGUAGE=\$voice_language
Environment=ZIME_VOICE_USE_HOTWORDS=0
Environment=ZIME_VOICE_ENABLE_CORRECTION=\$correction_enabled
Environment=ZIME_VOICE_CORRECTION_TIMEOUT_MS=\$correction_timeout_ms
Environment=ZIME_VOICE_CORRECTION_DEBUG=\$correction_debug
Environment="ZIME_VOICE_CORRECTION_PROMPT=\$correction_prompt"
Environment="ZIME_VOICE_CORRECTION_OLLAMA_HOST=\$correction_ollama_host"
Environment="ZIME_VOICE_CORRECTION_OLLAMA_MODEL=\$correction_ollama_model"
Environment="ZIME_VOICE_CORRECTION_OLLAMA_KEEPALIVE=\$correction_ollama_keepalive"
Environment=ZIME_VOICE_CORRECTION_OLLAMA_NUM_PREDICT=\$correction_ollama_num_predict
Environment=LD_LIBRARY_PATH=\$bundle/lib/sherpa-onnx/lib
ExecStart=\$bundle/bin/zime-voice
Restart=on-failure
RestartSec=2

[Install]
WantedBy=default.target
SERVICE

ibus write-cache || true
systemctl --user daemon-reload
systemctl --user enable zime-voice.service
systemctl --user restart zime-voice.service
ibus restart || true

print "installed bundled Zime"
print "version: \$release_version"
print "model type: \$model_type"
print "language: \$voice_language"
print "model: \$bundle/models/\$model_name"
print "punctuation: \$punct_enabled"
print "correction: \$correction_enabled"
if [[ "\$correction_enabled" -eq 1 ]]; then
  print "correction timeout: \${correction_timeout_ms}ms"
  print "correction debug: \$correction_debug"
  print "correction ollama host: \$correction_ollama_host"
  print "correction ollama model: \$correction_ollama_model"
  print "correction ollama num_predict: \$correction_ollama_num_predict"
  if [[ -n "\$correction_prompt" ]]; then
    print "custom correction prompt: 1"
  else
    print "custom correction prompt: 0"
  fi
fi
EOF
chmod +x "$bundle/install-bundle.zsh"

mkdir -p "$output_dir"
( cd "$staging" && tar -czf "$archive" "$package_name" )
rm -rf "$staging"

print "release package: $archive"
if command -v sha256sum >/dev/null 2>&1; then
  archive_file=${archive:t}
  ( cd "$output_dir" && sha256sum "$archive_file" > "${archive_file}.sha256" )
  print "checksum: ${archive}.sha256"
fi
du -sh "$archive" 2>/dev/null || true
