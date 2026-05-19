# Zime

这个项目由 Codex 生成。

[English](README.md)

Zime 是一款为个人本机环境定制的中文输入法：

- 系统目标：Debian 13 + GNOME + Wayland
- 开发语言：Zig
- 输入框架：IBus
- 中文引擎：Rime/librime
- 默认方案：rime-ice 雾凇拼音
- 支持范围：英文和中文拼音
- 可选能力：本地离线语音输入

这个项目不追求“跨所有桌面、所有发行版、所有输入方案”。它追求的是在当前这台 GNOME/Wayland 机器上稳定、好调试、中文输入效果好。

## 文档

- [架构说明](docs/ARCHITECTURE.zh-CN.md)：为什么选 IBus + Rime，以及运行时输入流程。
- [语音输入](docs/VOICE.zh-CN.md)：SenseVoice / FireRed / FunASR Nano / Qwen3-ASR 模型选择、部署、打包和隐私说明。
- [语音纠错实验记录](README.voice-correction-experiment.zh-CN.md)：ChineseErrorCorrector 和 Qwen 纠错测试结论，以及为什么不默认启用 LLM 纠错。
- [排障和调试](docs/TROUBLESHOOTING.zh-CN.md)：GNOME 输入源、Fcitx5 共存、常用检查命令。

## 快速安装

安装依赖：

```sh
sudo apt-get install libibus-1.0-dev librime-dev librime-data \
  librime-plugin-lua librime-plugin-octagram librime-plugin-charcode \
  pkg-config curl tar
```

如果系统没有 Zig，安装本地 Zig：

```sh
./scripts/install-zig-local.zsh
export PATH="$PWD/.zig/zig-x86_64-linux-0.16.0:$PATH"
```

安装 rime-ice：

```sh
./scripts/install-rime-ice.zsh
```

构建并注册输入法：

```sh
./scripts/install-user.zsh
```

然后在 GNOME 设置里添加：

```text
设置 -> 键盘 -> 输入源 -> Zime Pinyin
```

也可以直接写入 GNOME 输入源配置：

```sh
gsettings set org.gnome.desktop.input-sources sources "[('xkb', 'us'), ('ibus', 'zime')]"
```

## 语音输入

安装本地语音服务：

```sh
sudo apt-get install pipewire-bin coreutils
./scripts/install-voice.zsh
```

默认语音模型是 `sense-voice`。可以显式选择：

```sh
./scripts/install-voice.zsh --model sense-voice
./scripts/install-voice.zsh --model fire-red-ctc
./scripts/install-voice.zsh --model fire-red-aed
./scripts/install-voice.zsh --model funasr-nano
./scripts/install-voice.zsh --model qwen3-asr
```

语音模型和 sherpa-onnx 会先缓存到项目目录 `.deps/voice/`，安装时再拷到用户数据目录，避免安装和打包重复下载。

SenseVoice 默认使用自动语种，适合中英混合。如果你只说中文短句，也可以固定成 `zh`：

```sh
./scripts/install-voice.zsh --model sense-voice --language zh
```

日常建议：

- `sense-voice`：轻量，短句和日常输入更均衡，自带标点。
- `fire-red-ctc`：更大，但 CPU 速度不错，适合稍长听写，默认接本地标点模型。
- `fire-red-aed`：主要用于和 CTC 对比，不建议先作为日常默认。
- `funasr-nano`：更大，支持中英日和中文方言，适合试验中英混合、口语和方言识别，自带标点。
- `qwen3-asr`：更大，语言和方言覆盖最广，适合高准确率实验，自带标点。

使用方式：切到 `Zime Pinyin`，按住 `Alt` 说话，松开后识别并上屏。Alt 组合键不会触发语音输入。

可以接一个本地纠错小模型做后处理，默认关闭：

```sh
./scripts/install-voice.zsh \
  --model qwen3-asr \
  --with-correction
```

纠错会直接调用本机 Ollama API，默认模型是 `qwen3:4b-instruct-2507-q4_K_M`；失败或超时会自动回退原文。

详细模型能力见 [语音输入文档](docs/VOICE.zh-CN.md)。

## Release 打包

打包含模型的本机 release。包内只放运行时二进制、sherpa-onnx 运行库、模型文件和部署脚本：

```sh
./scripts/package-release.zsh --model fire-red-ctc
```

输出类似：

```text
dist/zime-版本-日期-模型-linux-x86_64.tar.gz
```

解压后运行：

```sh
./install-bundle.zsh
```

部署脚本会按解压后的路径生成用户级 IBus component 和 `zime-voice` systemd service。

## 键盘行为

- 单按 `Shift`：切换中文/英文文本输入。
- `Shift` 组合键：仍按普通组合键处理，不触发切换。
- 语音输入仍只由 `Alt` 按住说话触发，不受中英文模式影响。

## 常用命令

卸载 Zime 组件、模型和配置：

```sh
./scripts/uninstall.zsh --yes
```

构建：

```sh
./scripts/build.zsh
```

前台调试：

```sh
./scripts/debug.zsh
```

语音服务状态：

```sh
systemctl --user status zime-voice.service
zig-out/bin/zime-voice --self-test
```

## 常用路径

- Rime 用户数据：`${XDG_CONFIG_HOME:-$HOME/.config}/zime/rime`
- Rime 日志：`${XDG_CACHE_HOME:-$HOME/.cache}/zime/rime-logs`
- IBus component：`/usr/share/ibus/component/zime.xml`
- 构建产物：`zig-out/bin/zime-ibus`、`zig-out/bin/zime-voice`

## 当前边界

Zime 目前只面向这台机器和这套桌面：

- 不支持 fcitx5 前端。
- 不支持 KDE/X11 等其他桌面目标。
- 不实现自己的拼音算法。
- 不内置词库。
- 不追求多方案 UI。
- 语音输入只做按住说话，不做连续监听、唤醒词或语音命令。

这些限制是有意的。Zime 的核心目标是：在 Debian 13 + GNOME + Wayland 上，用 Zig 写一个可控、可调试的 IBus 前端，同时复用 Rime/rime-ice 的中文输入质量。
