# Zime Local Voice Input

[Back to README](../README.md)

Voice input is optional and isolated from the main IBus engine:

```text
zime-ibus
  -> Alt press/release
  -> Unix socket: $XDG_RUNTIME_DIR/zime-voice.sock
  -> zime-voice
  -> pw-record 16 kHz mono wav
  -> sherpa-onnx C API + SenseVoiceSmall / FireRedASR2 / FunASR Nano / Qwen3-ASR int8
  -> optional surrounding-text hotwords
  -> cleaned and punctuated text
  -> zime-ibus commit_text
```

This split keeps the ASR model, audio recording, and model-loading failures out of the critical typing path. If `zime-voice` is stopped or the model is missing, normal Pinyin input still works.

## Install

```sh
sudo apt-get install pipewire-bin coreutils
./scripts/install-voice.zsh
```

The installer downloads the sherpa-onnx shared C API library and a voice model, builds `zig-out/bin/zime-voice`, installs a user systemd service, and starts it.

Choose a model explicitly:

```sh
./scripts/install-voice.zsh --model sense-voice
./scripts/install-voice.zsh --model fire-red-ctc
./scripts/install-voice.zsh --model fire-red-aed
./scripts/install-voice.zsh --model funasr-nano
./scripts/install-voice.zsh --model qwen3-asr
```

SenseVoice defaults to `auto` for mixed Chinese/English dictation. For short
Chinese-only input, you can force `zh`:

```sh
./scripts/install-voice.zsh --model sense-voice --language zh
```

Downloads and extracted dependencies are cached inside the project first:

```text
.deps/voice/
```

The installer copies sherpa-onnx, the ASR model, and the punctuation model from
that cache into `${XDG_DATA_HOME:-$HOME/.local/share}/zime/voice`. The release
packager uses the same cache, so install and packaging do not download the same
dependencies twice. Override the cache location with `ZIME_VOICE_CACHE_DIR`.

Punctuation options:

```sh
./scripts/install-voice.zsh --model fire-red-ctc --with-punct
./scripts/install-voice.zsh --model fire-red-ctc --no-punct
```

## Model Choices

| Model type | Local size | Raw capability | Zime behavior | Best fit |
| --- | ---: | --- | --- | --- |
| `sense-voice` | ~230M | SenseVoiceSmall int8, multilingual ASR, built-in punctuation and SenseVoice tags | Defaults to `auto`, enables ITN, strips `<|...|>` tags, and skips the extra punctuation model; use `--language zh` for short Chinese-only input | Default choice. Balanced for mixed Chinese/English, short utterances, and lower memory use |
| `fire-red-ctc` | ~742M | FireRedASR2 CTC int8, Chinese/English ASR; the sherpa-onnx package uses only the encoder + CTC branch, not the attention decoder | Greedy decoding; raw text usually has no punctuation, so Zime runs local punctuation restoration by default | Recommended FireRed choice. Fast on CPU and better suited to longer dictation |
| `fire-red-aed` | ~1.2G | FireRedASR2 AED int8, Chinese/English ASR with encoder + decoder | Raw text usually has no punctuation, so Zime runs local punctuation restoration by default | Accuracy comparison against CTC. Larger and usually higher latency, not the daily default |
| `funasr-nano` | ~948M | FunASR Nano int8, Chinese/English/Japanese ASR; Chinese covers multiple dialects and regional accents | Uses `encoder_adaptor + llm + embedding + Qwen3 tokenizer`, enables ITN, skips the extra punctuation model by default; `auto` does not pass a language hint | Higher-accuracy experiment. Useful for mixed speech, spoken language, dialects, and longer dictation; larger memory footprint |
| `qwen3-asr` | ~1.9G | Qwen3-ASR 0.6B int8, supports Chinese, English, Cantonese, and about 30 languages; Chinese covers multiple dialects and regional accents | Uses `conv_frontend + encoder + decoder + tokenizer`; skips the extra punctuation model by default | Higher-accuracy experiment with broader coverage than FunASR Nano, at higher size and memory cost |
| Punctuation model | ~77M | FunASR CT-Transformer Chinese/English punctuation restoration; not an ASR model | Enabled by default for FireRed models and skipped by default for SenseVoice/FunASR Nano/Qwen3-ASR | Adds commas, periods, and similar punctuation to FireRed final text |

`fire-red-ctc` and `fire-red-aed` run local punctuation restoration on final text with `sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8`. `sense-voice`, `funasr-nano`, and `qwen3-asr` already emit punctuation, so they do not use the extra punctuation pass by default.

In practice, `sense-voice` is lighter and feels more balanced for short input; `fire-red-ctc` uses more memory but is a good CPU-friendly FireRed option for longer dictation; `funasr-nano` and `qwen3-asr` are larger but worth testing for mixed speech, dialects, spoken language, and complex scenarios; `fire-red-aed` is mainly kept for experiments and comparison.

## Usage

Use it from `Zime Pinyin` by holding `Alt`, speaking, then releasing the key. Zime shows `Voice: listening...` while recording and `Voice: recognizing...` while decoding. The recognized text is committed through IBus.

Alt combinations do not trigger voice input. If another key is pressed while Alt voice recording is active, Zime cancels that recording and lets the key event continue.

## Context And Hotwords

SenseVoice defaults to automatic language detection, mainly for mixed Chinese/English input. If short Chinese-only utterances become less stable, use `--language zh`.

Zime also asks IBus for surrounding text and sends a small hotword/context payload built from nearby text and the latest committed text. sherpa-onnx hotword support depends on the model, so hotwords are disabled by default for now; the context plumbing is kept for models where it is verified to help.

## Optional Ollama Correction

Zime can call a local Ollama model after ASR and before `commit_text`. It is disabled by default. The pipeline is:

```text
ASR -> tag cleanup -> optional punctuation -> Ollama /api/generate -> guard checks -> commit_text
```

If Ollama is unavailable, times out, returns empty output, returns multiple lines, drops sentence boundaries, drops question marks, or returns text that is unreasonably longer or shorter than the input, `zime-voice` falls back to the original recognition result.

Enable it with:

```sh
./scripts/install-voice.zsh \
  --model qwen3-asr \
  --with-correction \
  --correction-timeout-ms 8000
```

The default Ollama model is `qwen3:4b-instruct-2507-q4_K_M`. Pull it before first use:

```sh
ollama pull qwen3:4b-instruct-2507-q4_K_M
```

The correction prompt can be overridden with an environment variable. Use `{input}` as the recognized-text placeholder. If `{input}` is omitted, Zime treats the value as a rule prefix and appends `原句：...` plus `结果：` automatically. Use literal `\n` for newlines in install scripts or systemd environment:

```sh
ZIME_VOICE_CORRECTION_PROMPT='Only fix ASR typos. Do not rewrite meaning or delete words.\nInput: {input}\nOutput:' \
./scripts/install-voice.zsh --model qwen3-asr --with-correction
```

Override the Ollama endpoint or model with environment variables:

```sh
ZIME_VOICE_CORRECTION_OLLAMA_MODEL=qwen3:4b-instruct-2507-q4_K_M \
ZIME_VOICE_CORRECTION_OLLAMA_HOST=http://127.0.0.1:11434 \
./scripts/install-voice.zsh --model qwen3-asr --with-correction
```

Enable input/output logs while debugging:

```sh
./scripts/install-voice.zsh \
  --model qwen3-asr \
  --with-correction \
  --correction-timeout-ms 8000 \
  --correction-debug
```

Then watch `journalctl --user -u zime-voice.service -f` for `voice correction: input="..." output="..."`. This logs recognized text, so keep it temporary.

This correction path is intentionally conservative. It is useful for experimentation, but it is still a generative LLM step and should be tested against real daily input before enabling permanently.

## Environment

- Socket: `${ZIME_VOICE_SOCKET:-$XDG_RUNTIME_DIR/zime-voice.sock}`
- Model type: `ZIME_VOICE_MODEL_TYPE`, one of `sense-voice`, `fire-red-ctc`, `fire-red-aed`, `funasr-nano`, `qwen3-asr`
- Model directory: `ZIME_VOICE_MODEL_DIR`
- Punctuation: `ZIME_VOICE_ENABLE_PUNCT`; defaults to `0` for `sense-voice`, `funasr-nano`, and `qwen3-asr`, and `1` for FireRed models
- Punctuation model: `ZIME_VOICE_PUNCT_MODEL_DIR`
- Max recording length: `ZIME_VOICE_MAX_SECONDS`, default `60`
- Language hint: `ZIME_VOICE_LANGUAGE`, default `auto`; SenseVoice accepts `zh/en/ja/ko/yue`, FunASR Nano accepts `zh/en/ja`
- Hotwords: `ZIME_VOICE_USE_HOTWORDS`, default `0`; only enable for supported transducer models
- Correction: `ZIME_VOICE_ENABLE_CORRECTION`, default `0`
- Correction timeout: `ZIME_VOICE_CORRECTION_TIMEOUT_MS`, default `8000`
- Correction debug logs: `ZIME_VOICE_CORRECTION_DEBUG`, default `0`
- Correction prompt template: `ZIME_VOICE_CORRECTION_PROMPT`; defaults to Zime's conservative built-in correction prompt, supports `{input}` and `\n`
- Ollama host: `ZIME_VOICE_CORRECTION_OLLAMA_HOST`, default `${OLLAMA_HOST:-http://127.0.0.1:11434}`
- Ollama model: `ZIME_VOICE_CORRECTION_OLLAMA_MODEL`, default `qwen3:4b-instruct-2507-q4_K_M`
- Ollama keep-alive: `ZIME_VOICE_CORRECTION_OLLAMA_KEEPALIVE`, default `30m`
- Ollama max output tokens: `ZIME_VOICE_CORRECTION_OLLAMA_NUM_PREDICT`, default `64`
- sherpa-onnx install root for builds: `SHERPA_ONNX_ROOT`

## Release Bundle

```sh
./scripts/package-release.zsh --model fire-red-ctc
```

The bundle is written to `dist/zime-version-date-model-linux-x86_64.tar.gz`. It contains only `bin/`, `lib/sherpa-onnx/`, `models/`, and `install-bundle.zsh`; the deployment script generates the user IBus component and systemd service from the extracted path.

After extracting it, run:

```sh
./install-bundle.zsh
```

## Uninstall

Remove Zime components, the user service, models, config, and the project voice
cache:

```sh
./scripts/uninstall.zsh --yes
```

Keep the project-local model cache:

```sh
./scripts/uninstall.zsh --yes --keep-project-cache
```

The uninstall script does not remove apt/system dependencies.

## Build Boundary

- `./scripts/build.zsh` builds only `zime-ibus`.
- `zig build -Dvoice=true` also builds `zime-voice`.
- `-Dvoice=true` requires `SHERPA_ONNX_ROOT` to point at a sherpa-onnx shared-lib install.

## Privacy

`zime-voice` is local. Audio is recorded to a temporary wav file under the user runtime directory, decoded locally by sherpa-onnx, and then deleted. No audio is uploaded by Zime. If Ollama correction is enabled, recognized text is sent only to the configured Ollama host, which defaults to the local machine.
