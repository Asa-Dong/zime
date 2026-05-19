# Zime Troubleshooting

[Back to README](../README.md)

## GNOME Input Source

After installation, add **Zime Pinyin** in GNOME Settings -> Keyboard -> Input Sources.

If the settings UI does not keep it, set it directly:

```sh
gsettings set org.gnome.desktop.input-sources sources "[('xkb', 'us'), ('ibus', 'zime')]"
```

If GNOME cannot find Zime, check:

```sh
ibus read-cache | rg "Zime Pinyin|<name>zime</name>"
ibus list-engine | rg "zime - Zime Pinyin"
```

## Fcitx5

Zime is an IBus engine. Fcitx5 packages may stay installed, but do not let Fcitx5 run as the active input-method framework in the same GNOME/Wayland session.

If Fcitx5, KIMPanel, or Fcitx5 autostart is running, Zime may briefly appear in GNOME Settings and then disappear again. That is an input-framework conflict, not a lost Zime component.

For the IBus/Zime setup:

```sh
gnome-extensions disable kimpanel@kde.org
mv ~/.config/autostart/org.fcitx.Fcitx5.desktop \
  ~/.config/autostart/org.fcitx.Fcitx5.desktop.disabled
pkill -x fcitx5 || true
systemctl --user restart org.freedesktop.IBus.session.GNOME.service
gsettings set org.gnome.desktop.input-sources sources "[('xkb', 'us'), ('ibus', 'zime')]"
```

Expected checks:

```sh
ibus engine
ps -e -o comm,args | rg "ibus-daemon|zime-ibus|fcitx5"
```

The ideal state is:

- `ibus engine` prints `zime`
- `ibus-daemon` is running
- `zime-ibus` is running
- no active `fcitx5` process is managing input

## Keyboard Behavior

- Press `Shift` alone to toggle Chinese/English text input.
- `Shift` + another key behaves as a normal key combination and does not toggle.
- Holding `Alt` triggers voice input; speech recognition does not read or change Rime's Chinese/English text input mode.

## Debug

Run the engine in the foreground:

```sh
./scripts/debug.zsh
```

Override Rime paths while debugging:

```sh
ZIME_RIME_USER_DIR=/tmp/zime-rime ZIME_RIME_LOG_DIR=/tmp/zime-logs ./scripts/debug.zsh
```

Useful checks:

```sh
./scripts/build.zsh
ibus read-cache | rg "Zime Pinyin|<name>zime</name>"
ibus list-engine | rg "zime - Zime Pinyin"
gsettings get org.gnome.desktop.input-sources sources
rime_deployer --build ~/.config/zime/rime /usr/share/rime-data ~/.config/zime/rime/build
```

## Voice Service

```sh
systemctl --user status zime-voice.service
zig-out/bin/zime-voice --self-test
printf '%s\n' '{"cmd":"status","request_id":"manual"}' \
  | socat - UNIX-CONNECT:${XDG_RUNTIME_DIR}/zime-voice.sock
```

Common directions:

- Socket cannot connect: check whether `zime-voice.service` is running.
- Model is missing: rerun `./scripts/install-voice.zsh --model fire-red-ctc`.
- Recording fails: confirm `pw-record` exists and PipeWire input is working.
- Alt release commits nothing: run `zig-out/bin/zime-voice --self-test` to separate model issues from microphone issues.

## Uninstall

```sh
./scripts/uninstall.zsh --yes
```

This removes the Zime IBus component, `zime-voice.service`, user config, user
data models, and the project-local `.deps/voice` cache. It does not uninstall
apt/system dependencies.

## References

- Rime/librime: https://github.com/rime/librime
- ibus-rime: https://github.com/rime/ibus-rime
- IBus: https://github.com/ibus/ibus
- rime-ice: https://github.com/iDvel/rime-ice
- sherpa-onnx SenseVoice: https://k2-fsa.github.io/sherpa/onnx/sense-voice/index.html
- sherpa-onnx FireRedASR: https://k2-fsa.github.io/sherpa/onnx/FireRedAsr/pretrained.html
- sherpa-onnx FunASR Nano: https://k2-fsa.github.io/sherpa/onnx/funasr-nano/pretrained.html
- sherpa-onnx Qwen3-ASR: https://k2-fsa.github.io/sherpa/onnx/qwen3-asr/pretrained.html
- sherpa-onnx punctuation: https://k2-fsa.github.io/sherpa/onnx/punctuation/pretrained_models.html
- Zig: https://ziglang.org/
