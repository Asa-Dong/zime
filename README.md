# Zime

This project was generated with Codex.

[中文说明](README.zh-CN.md)

Zime is a personal Zig input method for Debian 13 + GNOME + Wayland. It is an
IBus frontend that delegates Chinese conversion quality to Rime/librime and uses
rime-ice as the default Simplified Chinese Pinyin schema. It also has an
optional fully local push-to-talk voice input service.

The project is intentionally narrow: one desktop stack, one input framework, one
Chinese input style, and a local-first debugging workflow.

## Docs

- [Architecture](docs/ARCHITECTURE.md): why Zime uses IBus + Rime and how input flows.
- [Voice input](docs/VOICE.md): SenseVoice / FireRed / FunASR Nano / Qwen3-ASR model choices, install, release packaging, privacy, and optional Qwen correction.
- [Troubleshooting](docs/TROUBLESHOOTING.md): GNOME input sources, Fcitx5 coexistence, and debug commands.

## Quick Install

Install native dependencies:

```sh
sudo apt-get install libibus-1.0-dev librime-dev librime-data \
  librime-plugin-lua librime-plugin-octagram librime-plugin-charcode \
  pkg-config curl tar
```

Install Zig locally if `zig` is not already available:

```sh
./scripts/install-zig-local.zsh
export PATH="$PWD/.zig/zig-x86_64-linux-0.16.0:$PATH"
```

Install rime-ice:

```sh
./scripts/install-rime-ice.zsh
```

Build and register the engine:

```sh
./scripts/install-user.zsh
```

Then add **Zime Pinyin** in GNOME Settings -> Keyboard -> Input Sources. If the
settings UI does not keep it, set it directly:

```sh
gsettings set org.gnome.desktop.input-sources sources "[('xkb', 'us'), ('ibus', 'zime')]"
```

## Voice Input

Install the local voice service:

```sh
sudo apt-get install pipewire-bin coreutils
./scripts/install-voice.zsh
```

The default voice model is `sense-voice`. You can choose one explicitly:

```sh
./scripts/install-voice.zsh --model sense-voice
./scripts/install-voice.zsh --model fire-red-ctc
./scripts/install-voice.zsh --model fire-red-aed
./scripts/install-voice.zsh --model funasr-nano
./scripts/install-voice.zsh --model qwen3-asr
```

Voice models and sherpa-onnx are cached first under `.deps/voice/` in this
project, then copied into the user data directory. This keeps install and
release packaging from downloading the same dependencies twice.

SenseVoice now defaults to automatic language detection for mixed
Chinese/English dictation. For short Chinese-only input, you can force `zh`:

```sh
./scripts/install-voice.zsh --model sense-voice --language zh
```

Daily-use guidance:

- `sense-voice`: lighter, balanced for short everyday input, built-in punctuation.
- `fire-red-ctc`: larger but fast on CPU, better for longer dictation, uses local punctuation by default.
- `fire-red-aed`: mainly kept for comparison against CTC, not the first daily default.
- `funasr-nano`: larger, supports Chinese/English/Japanese and Chinese dialects, useful for mixed speech and dialect experiments, built-in punctuation.
- `qwen3-asr`: larger, broad language and dialect coverage, useful as a higher-accuracy experiment, built-in punctuation.

Use it from `Zime Pinyin` by holding `Alt`, speaking, then releasing the key.
Alt combinations do not trigger voice input.

You can optionally add local Ollama text correction as a post-processing step:

```sh
./scripts/install-voice.zsh \
  --model qwen3-asr \
  --with-correction
```

Correction calls the local Ollama API directly. The default model is `qwen3:4b-instruct-2507-q4_K_M`; failures and timeouts fall back to the original text.

See [Voice input](docs/VOICE.md) for model details.

## Release Bundle

Build a local release bundle with only runtime binaries, sherpa-onnx libraries,
model files, and the deployment script:

```sh
./scripts/package-release.zsh --model fire-red-ctc
```

The archive is written under:

```text
dist/zime-version-date-model-linux-x86_64.tar.gz
```

After extracting it, run:

```sh
./install-bundle.zsh
```

The deployment script generates the user IBus component and `zime-voice`
systemd service from the bundled paths.

## Keyboard Behavior

- Press `Shift` alone to toggle Chinese/English text input.
- `Shift` combinations still behave as normal key combinations and do not toggle.
- Voice input is still triggered only by holding `Alt`; the text input mode does not affect speech recognition.

## Common Commands

Uninstall Zime components, models, and config:

```sh
./scripts/uninstall.zsh --yes
```

Build:

```sh
./scripts/build.zsh
```

Run in the foreground:

```sh
./scripts/debug.zsh
```

Check the voice service:

```sh
systemctl --user status zime-voice.service
zig-out/bin/zime-voice --self-test
```

## Useful Paths

- Rime user data: `${XDG_CONFIG_HOME:-$HOME/.config}/zime/rime`
- Rime logs: `${XDG_CACHE_HOME:-$HOME/.cache}/zime/rime-logs`
- IBus component: `/usr/share/ibus/component/zime.xml`
- Local build output: `zig-out/bin/zime-ibus`, `zig-out/bin/zime-voice`

## Scope

Zime currently targets this one desktop setup:

- No Fcitx5 frontend.
- No KDE/X11 target.
- No custom Pinyin algorithm.
- No bundled dictionary engine.
- No multi-schema UI.
- Voice input is push-to-talk only, with no continuous listening, wake word, or voice commands.
