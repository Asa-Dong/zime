#!/usr/bin/env zsh

zime_voice_punct_model_name="sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8"

zime_voice_supported_models() {
  print "sense-voice"
  print "fire-red-ctc"
  print "fire-red-aed"
  print "funasr-nano"
  print "qwen3-asr"
}

zime_voice_model_info() {
  local raw=$1
  case "$raw" in
    sensevoice|sense-voice)
      zime_voice_model_type="sense-voice"
      zime_voice_model_label="SenseVoiceSmall int8"
      zime_voice_model_name="sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17"
      zime_voice_required_model_files=(model.int8.onnx tokens.txt)
      ;;
    firered|fire-red|firered-ctc|fire-red-ctc)
      zime_voice_model_type="fire-red-ctc"
      zime_voice_model_label="FireRedASR2 CTC int8"
      zime_voice_model_name="sherpa-onnx-fire-red-asr2-ctc-zh_en-int8-2026-02-25"
      zime_voice_required_model_files=(model.int8.onnx tokens.txt)
      ;;
    firered-aed|fire-red-aed)
      zime_voice_model_type="fire-red-aed"
      zime_voice_model_label="FireRedASR2 AED int8"
      zime_voice_model_name="sherpa-onnx-fire-red-asr2-zh_en-int8-2026-02-26"
      zime_voice_required_model_files=(encoder.int8.onnx decoder.int8.onnx tokens.txt)
      ;;
    funasr|fun-asr|funasr-nano|fun-asr-nano)
      zime_voice_model_type="funasr-nano"
      zime_voice_model_label="FunASR Nano int8"
      zime_voice_model_name="sherpa-onnx-funasr-nano-int8-2025-12-30"
      zime_voice_required_model_files=(
        encoder_adaptor.int8.onnx
        llm.int8.onnx
        embedding.int8.onnx
        Qwen3-0.6B/tokenizer.json
        Qwen3-0.6B/vocab.json
        Qwen3-0.6B/merges.txt
      )
      ;;
    qwen3|qwen3-asr|qwen-asr)
      zime_voice_model_type="qwen3-asr"
      zime_voice_model_label="Qwen3-ASR 0.6B int8"
      zime_voice_model_name="sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25"
      zime_voice_required_model_files=(
        conv_frontend.onnx
        encoder.int8.onnx
        decoder.int8.onnx
        tokenizer/vocab.json
        tokenizer/merges.txt
        tokenizer/tokenizer_config.json
      )
      ;;
    *)
      return 1
      ;;
  esac
}

zime_voice_default_punct_enabled() {
  local model_type=$1
  if [[ "$model_type" == "sense-voice" || "$model_type" == "funasr-nano" || "$model_type" == "qwen3-asr" ]]; then
    print 0
  else
    print 1
  fi
}

zime_voice_normalize_punct_enabled() {
  local value=$1
  case "$value" in
    1|true|TRUE|yes|YES|on|ON)
      print 1
      ;;
    0|false|FALSE|no|NO|off|OFF)
      print 0
      ;;
    *)
      return 1
      ;;
  esac
}

zime_voice_cache_dir() {
  local root=$1
  print "${ZIME_VOICE_CACHE_DIR:-$root/.deps/voice}"
}

zime_voice_sherpa_dir_name() {
  local sherpa_version=$1
  print "sherpa-onnx-${sherpa_version}-linux-x64-shared-lib"
}

zime_voice_model_ready() {
  local dir=$1
  shift
  local rel
  for rel in "$@"; do
    if [[ ! -e "$dir/$rel" ]]; then
      return 1
    fi
  done
  return 0
}

zime_voice_normalize_model_dir() {
  local dir=$1
  if [[ -d "$dir/Qwen3-0.6 B" && ! -e "$dir/Qwen3-0.6B" ]]; then
    mv "$dir/Qwen3-0.6 B" "$dir/Qwen3-0.6B"
  fi
}

zime_voice_ensure_archive() {
  local label=$1
  local url=$2
  local archive_path=$3

  mkdir -p "${archive_path:h}"
  if [[ -f "$archive_path" ]]; then
    return 0
  fi

  local tmp_archive="${archive_path}.tmp.$$"
  print -u2 "downloading $label..."
  curl -fL "$url" -o "$tmp_archive"
  mv "$tmp_archive" "$archive_path"
}

zime_voice_seed_dir() {
  local target=$1
  shift
  local seed
  for seed in "$@"; do
    if [[ -n "$seed" && -d "$seed" ]]; then
      if [[ "${seed:A}" == "${target:A}" ]]; then
        continue
      fi
      rm -rf "$target"
      mkdir -p "${target:h}"
      cp -a "$seed" "$target"
      return 0
    fi
  done
  return 1
}

zime_voice_cache_sherpa() {
  local cache_dir=$1
  local sherpa_version=$2
  local sherpa_archive=$3
  local sherpa_url=$4
  shift 4
  local seed_roots=("$@")
  local dir_name
  dir_name=$(zime_voice_sherpa_dir_name "$sherpa_version")
  local target="$cache_dir/$dir_name"

  if [[ -f "$target/lib/libsherpa-onnx-c-api.so" ]]; then
    print "$target"
    return 0
  fi

  if zime_voice_seed_dir "$target" "${seed_roots[@]}"; then
    print "$target"
    return 0
  fi

  local archive_path="$cache_dir/archives/$sherpa_archive"
  zime_voice_ensure_archive "sherpa-onnx shared library" "$sherpa_url" "$archive_path"
  mkdir -p "$cache_dir"
  tar -xjf "$archive_path" -C "$cache_dir"

  if [[ ! -f "$target/lib/libsherpa-onnx-c-api.so" ]]; then
    print -u2 "could not prepare sherpa-onnx under $target"
    return 1
  fi
  print "$target"
}

zime_voice_cache_model() {
  local cache_dir=$1
  local label=$2
  local name=$3
  local archive=$4
  local url=$5
  local seed_dir=$6
  shift 6
  local required_files=("$@")
  local target="$cache_dir/models/$name"

  if [[ -d "$target" ]]; then
    zime_voice_normalize_model_dir "$target"
  fi

  if zime_voice_model_ready "$target" "${required_files[@]}"; then
    print "$target"
    return 0
  fi

  if [[ -n "$seed_dir" && -d "$seed_dir" ]] && zime_voice_model_ready "$seed_dir" "${required_files[@]}"; then
    if [[ "${seed_dir:A}" == "${target:A}" ]]; then
      print "$target"
      return 0
    fi
    rm -rf "$target"
    mkdir -p "${target:h}"
    cp -a "$seed_dir" "$target"
    zime_voice_normalize_model_dir "$target"
    print "$target"
    return 0
  fi

  local archive_path="$cache_dir/archives/$archive"
  zime_voice_ensure_archive "$label model" "$url" "$archive_path"
  mkdir -p "$cache_dir/models"
  tar -xjf "$archive_path" -C "$cache_dir/models"
  zime_voice_normalize_model_dir "$target"

  if ! zime_voice_model_ready "$target" "${required_files[@]}"; then
    print -u2 "could not prepare model under $target"
    return 1
  fi
  print "$target"
}

zime_voice_install_dir_from_cache() {
  local cache_source=$1
  local install_parent=$2
  local name=${cache_source:t}
  local install_target="$install_parent/$name"

  mkdir -p "$install_parent"
  if [[ "$cache_source" != "$install_target" ]]; then
    rm -rf "$install_target"
    cp -a "$cache_source" "$install_target"
  fi
  print "$install_target"
}
