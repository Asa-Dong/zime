# Zime 排障和调试

[返回 README](../README.zh-CN.md)

## GNOME 输入源

安装后在 GNOME 设置里添加：

```text
设置 -> 键盘 -> 输入源 -> Zime Pinyin
```

也可以直接写入 GNOME 输入源配置：

```sh
gsettings set org.gnome.desktop.input-sources sources "[('xkb', 'us'), ('ibus', 'zime')]"
```

如果 GNOME 设置里搜不到，先检查：

```sh
ibus read-cache | rg "Zime Pinyin|<name>zime</name>"
ibus list-engine | rg "zime - Zime Pinyin"
```

## Fcitx5 共存说明

Zime 是 IBus engine。fcitx5 可以继续安装在系统里，但同一个 GNOME/Wayland 会话不要同时让 fcitx5 和 IBus 接管输入法。

如果 fcitx5、KIMPanel 或 fcitx5 autostart 正在运行，可能出现这种现象：

- Zime 刚在 GNOME 设置里出现。
- 过一会儿又消失。
- 输入源列表被改回只剩键盘布局。

这是输入法框架层面的冲突，不是 Zime 的 component 丢了。

使用 IBus/Zime 时，建议：

```sh
gnome-extensions disable kimpanel@kde.org
mv ~/.config/autostart/org.fcitx.Fcitx5.desktop \
  ~/.config/autostart/org.fcitx.Fcitx5.desktop.disabled
pkill -x fcitx5 || true
systemctl --user restart org.freedesktop.IBus.session.GNOME.service
gsettings set org.gnome.desktop.input-sources sources "[('xkb', 'us'), ('ibus', 'zime')]"
```

检查状态：

```sh
ibus engine
ps -e -o comm,args | rg "ibus-daemon|zime-ibus|fcitx5"
```

理想状态是：

- `ibus engine` 输出 `zime`
- 进程里有 `ibus-daemon`
- 进程里有 `zime-ibus`
- 进程里没有正在接管输入的 `fcitx5`

## 键盘行为

- 单按 `Shift`：切换中文/英文文本输入。
- `Shift` + 其他键：按普通组合键处理，不触发中英文切换。
- 按住 `Alt`：触发语音输入；语音识别不读取也不改变 Rime 的中英文文本输入模式。

## 前台调试

```sh
./scripts/debug.zsh
```

临时换 Rime 目录：

```sh
ZIME_RIME_USER_DIR=/tmp/zime-rime ZIME_RIME_LOG_DIR=/tmp/zime-logs ./scripts/debug.zsh
```

常用检查：

```sh
./scripts/build.zsh
ibus read-cache | rg "Zime Pinyin|<name>zime</name>"
ibus list-engine | rg "zime - Zime Pinyin"
gsettings get org.gnome.desktop.input-sources sources
rime_deployer --build ~/.config/zime/rime /usr/share/rime-data ~/.config/zime/rime/build
```

## 语音服务排障

```sh
systemctl --user status zime-voice.service
zig-out/bin/zime-voice --self-test
printf '%s\n' '{"cmd":"status","request_id":"manual"}' \
  | socat - UNIX-CONNECT:${XDG_RUNTIME_DIR}/zime-voice.sock
```

常见方向：

- socket 连不上：确认 `zime-voice.service` 是否运行。
- 模型缺失：重新执行 `./scripts/install-voice.zsh --model fire-red-ctc`。
- 录音失败：确认 `pw-record` 存在，且 PipeWire 输入设备正常。
- 松开 Alt 后没有文本：先跑 `zig-out/bin/zime-voice --self-test` 区分模型问题和麦克风问题。

## 卸载

```sh
./scripts/uninstall.zsh --yes
```

这个脚本会移除 Zime 的 IBus component、`zime-voice.service`、用户配置、用户数据模型和项目内 `.deps/voice` 缓存，但不会卸载 apt/system 依赖。

## 参考

- Rime/librime: https://github.com/rime/librime
- ibus-rime: https://github.com/rime/ibus-rime
- IBus: https://github.com/ibus/ibus
- rime-ice: https://github.com/iDvel/rime-ice
- sherpa-onnx SenseVoice: https://k2-fsa.github.io/sherpa/onnx/sense-voice/index.html
- sherpa-onnx FireRedASR: https://k2-fsa.github.io/sherpa/onnx/FireRedAsr/pretrained.html
- sherpa-onnx FunASR Nano: https://k2-fsa.github.io/sherpa/onnx/funasr-nano/pretrained.html
- sherpa-onnx Qwen3-ASR: https://k2-fsa.github.io/sherpa/onnx/qwen3-asr/pretrained.html
- sherpa-onnx punctuation: https://k2-fsa.github.io/sherpa/onnx/punctuation/pretrained_models.html
- sherpa-onnx C API: https://k2-fsa.github.io/sherpa/onnx/sense-voice/c-api.html
- Zig: https://ziglang.org/
