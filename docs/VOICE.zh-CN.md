# Zime 本地离线语音输入

[返回 README](../README.zh-CN.md)

Zime 的语音输入是可选能力，并且故意做成独立进程：

```text
zime-ibus
  -> Alt press/release
  -> Unix socket: $XDG_RUNTIME_DIR/zime-voice.sock
  -> zime-voice
  -> pw-record 录音为 16 kHz mono wav
  -> sherpa-onnx C API + SenseVoiceSmall / FireRedASR2 / FunASR Nano / Qwen3-ASR int8
  -> 可选 surrounding-text 热词上下文
  -> 清洗和标点后的文本
  -> zime-ibus commit_text 上屏
```

这样做的原因是：ASR 模型加载、音频录制、动态库链接都比普通按键输入复杂。把它们放在 `zime-voice` 里，即使语音服务没启动、模型缺失或识别失败，也不会拖垮 `zime-ibus` 的日常拼音输入。

## 安装

```sh
sudo apt-get install pipewire-bin coreutils
./scripts/install-voice.zsh
```

安装脚本会下载并安装：

- sherpa-onnx shared C API
- 默认模型：`sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17`
- `zig-out/bin/zime-voice`
- `~/.config/systemd/user/zime-voice.service`

选择模型：

```sh
./scripts/install-voice.zsh --model sense-voice
./scripts/install-voice.zsh --model fire-red-ctc
./scripts/install-voice.zsh --model fire-red-aed
./scripts/install-voice.zsh --model funasr-nano
./scripts/install-voice.zsh --model qwen3-asr
```

SenseVoice 默认语言是 `auto`，中英混合输入更合理。如果只说中文短句，可以固定为 `zh`：

```sh
./scripts/install-voice.zsh --model sense-voice --language zh
```

下载和解压会先进入项目内缓存目录：

```text
.deps/voice/
```

安装脚本会从这个缓存拷贝 sherpa-onnx、识别模型和标点模型到 `${XDG_DATA_HOME:-$HOME/.local/share}/zime/voice`。打包脚本也复用同一个缓存，所以不会因为安装和打包重复下载。可以用 `ZIME_VOICE_CACHE_DIR` 改缓存位置。

标点开关：

```sh
./scripts/install-voice.zsh --model fire-red-ctc --with-punct
./scripts/install-voice.zsh --model fire-red-ctc --no-punct
```

## 模型能力对比

| 模型类型 | 本地大小 | 原始能力 | Zime 中的处理 | 适合场景 |
| --- | ---: | --- | --- | --- |
| `sense-voice` | 约 230M | SenseVoiceSmall int8，多语种识别，模型自带标点和 SenseVoice 标签 | 默认 `auto`，开启 ITN，清理 `<|...|>` 标签，不再额外跑标点模型；中文短句可用 `--language zh` | 默认方案。中英混合、短句和日常输入综合更均衡 |
| `fire-red-ctc` | 约 742M | FireRedASR2 CTC int8，中英识别；sherpa-onnx 包只使用 encoder + CTC 分支，不用 attention decoder | 贪心解码，raw 结果通常没有标点，Zime 默认追加本地标点恢复 | 当前推荐的 FireRed 方案。CPU 速度好，适合稍长的连续听写 |
| `fire-red-aed` | 约 1.2G | FireRedASR2 AED int8，中英识别，包含 encoder + decoder | raw 结果通常没有标点，Zime 默认追加本地标点恢复 | 用来和 CTC 对比准确率。体积和延迟更高，不作为默认方案 |
| `funasr-nano` | 约 948M | FunASR Nano int8，支持中文、英文、日文；中文覆盖多种方言和地方口音 | 使用 `encoder_adaptor + llm + embedding + Qwen3 tokenizer`，开启 ITN，默认不额外跑标点模型；`auto` 时不传语言 hint | 高准确率实验方案。适合中英混合、口语、方言和稍长听写；体积和内存占用更高 |
| `qwen3-asr` | 约 1.9G | Qwen3-ASR 0.6B int8，支持中英粤等 30 种语言，中文覆盖多种方言和地方口音 | 使用 `conv_frontend + encoder + decoder + tokenizer`，默认不额外跑标点模型 | 高准确率实验方案。覆盖面比 FunASR Nano 更广，但体积和内存压力也更高 |
| 标点模型 | 约 77M | FunASR CT-Transformer 中英文标点恢复，不做语音识别 | `fire-red-ctc`、`fire-red-aed` 默认启用；`sense-voice`、`funasr-nano` 和 `qwen3-asr` 默认不用 | 给 FireRed 的 final 文本补逗号、句号等 |

`fire-red-ctc` 和 `fire-red-aed` 默认会在 final 上屏前调用本地标点模型 `sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8`。`sense-voice`、`funasr-nano` 和 `qwen3-asr` 本身带标点，默认不重复处理。标点后处理完全本地运行，不上传文本。

经验取舍：`sense-voice` 更轻，短句和立即输入的体感更均衡；`fire-red-ctc` 吃内存更多，但速度不错，配合标点模型更适合长一点的听写；`funasr-nano` 和 `qwen3-asr` 更大，适合验证中英混合、方言、口语和复杂场景准确率；`fire-red-aed` 主要用于实验对比，不建议先作为日常默认。

## 使用方式

1. 切到 `Zime Pinyin`。
2. 按住 `Alt` 开始说话。
3. 松开按键后识别，识别结果通过 IBus 上屏。

录音中会显示 `Voice: listening...`，识别中会显示 `Voice: recognizing...`。如果 Rime 当前有未完成的拼音串，开始语音输入时会先清掉 composition，避免拼音串和语音文本混在一起。

Alt 组合键不会触发语音输入。如果按住 Alt 录音时又按了其他键，Zime 会取消这次录音，并把这个组合键事件放行。

## 上下文和热词

SenseVoice 默认走自动语种判断，主要是为了中英混合输入。纯中文短句如果觉得不稳，可以用 `--language zh` 固定中文。

Zime 也会向 IBus 请求 surrounding text，把光标附近文本和最近一次上屏文本整理成一小段上下文热词，随本次语音请求发给 `zime-voice`。注意：sherpa-onnx 的 hotwords 支持取决于具体模型，当前默认禁用 hotwords；这部分先作为上下文管线保留，方便后续只在确认有效的模型上开启。

## 可选 Ollama 纠错

Zime 支持一个默认关闭的内置 Ollama 纠错后处理，用来测试本地小型 LLM 对 ASR 文本的修复效果。流程是：

```text
ASR 识别 -> SenseVoice 标签清理 -> 可选标点恢复 -> Ollama /api/generate -> guard 校验 -> commit_text
```

纠错失败、Ollama 不可用、输出为空、输出多行、丢句、丢问号、明显过长或明显缩短时，`zime-voice` 会丢弃纠错结果并使用原始识别文本。

启用方式：

```sh
./scripts/install-voice.zsh \
  --model qwen3-asr \
  --with-correction \
  --correction-timeout-ms 8000
```

调试时可以打开纠错输入/输出日志：

```sh
./scripts/install-voice.zsh \
  --model qwen3-asr \
  --with-correction \
  --correction-timeout-ms 8000 \
  --correction-debug
```

默认调用本机 Ollama 的 `qwen3:4b-instruct-2507-q4_K_M`。首次使用前需要先拉模型：

```sh
ollama pull qwen3:4b-instruct-2507-q4_K_M
```

提示词可以通过变量覆盖。模板里写 `{input}` 表示识别文本；如果不写 `{input}`，Zime 会把变量内容当作规则前缀，并自动追加 `原句：...` 和 `结果：`。在安装脚本或 systemd 环境里要用字面量 `\n` 表示换行：

```sh
ZIME_VOICE_CORRECTION_PROMPT='只修正语音识别错字，不改写语义，不删词。\n原句：{input}\n结果：' \
./scripts/install-voice.zsh --model qwen3-asr --with-correction
```

然后用 `journalctl --user -u zime-voice.service -f` 查看 `voice correction: input="..." output="..."`。这个日志会记录识别文本，只建议临时打开。

`ChineseErrorCorrector3-4B-GGUF` 和 `Qwen3-4B-Instruct-2507 Q4_K_M` 的测试结论见 [语音纠错实验记录](../README.voice-correction-experiment.zh-CN.md)。当前结论是 Qwen 初测更稳，但生成式 LLM 仍只作为实验功能，不默认开启。

## 常用环境变量

- Socket：`${ZIME_VOICE_SOCKET:-$XDG_RUNTIME_DIR/zime-voice.sock}`
- 模型类型：`ZIME_VOICE_MODEL_TYPE`，可选 `sense-voice`、`fire-red-ctc`、`fire-red-aed`、`funasr-nano`、`qwen3-asr`
- 模型目录：`ZIME_VOICE_MODEL_DIR`
- 标点开关：`ZIME_VOICE_ENABLE_PUNCT`，`sense-voice`、`funasr-nano` 和 `qwen3-asr` 默认 `0`，FireRed 模型默认 `1`
- 标点模型目录：`ZIME_VOICE_PUNCT_MODEL_DIR`
- 最长录音：`ZIME_VOICE_MAX_SECONDS`，默认 `60`
- 语言 hint：`ZIME_VOICE_LANGUAGE`，默认 `auto`；SenseVoice 可用 `zh/en/ja/ko/yue`，FunASR Nano 可用 `zh/en/ja`
- 热词开关：`ZIME_VOICE_USE_HOTWORDS`，默认 `0`；只建议在支持 hotwords 的 transducer 模型上开启
- 纠错开关：`ZIME_VOICE_ENABLE_CORRECTION`，默认 `0`
- 纠错超时：`ZIME_VOICE_CORRECTION_TIMEOUT_MS`，默认 `8000`
- 纠错调试日志：`ZIME_VOICE_CORRECTION_DEBUG`，默认 `0`
- 纠错提示词模板：`ZIME_VOICE_CORRECTION_PROMPT`，默认使用内置保守纠错提示词；支持 `{input}` 占位和 `\n` 换行转义
- Ollama 地址：`ZIME_VOICE_CORRECTION_OLLAMA_HOST`，默认 `${OLLAMA_HOST:-http://127.0.0.1:11434}`
- Ollama 纠错模型：`ZIME_VOICE_CORRECTION_OLLAMA_MODEL`，默认 `qwen3:4b-instruct-2507-q4_K_M`
- Ollama keep-alive：`ZIME_VOICE_CORRECTION_OLLAMA_KEEPALIVE`，默认 `30m`
- Ollama 输出 token 数：`ZIME_VOICE_CORRECTION_OLLAMA_NUM_PREDICT`，默认 `64`
- sherpa-onnx 构建根目录：`SHERPA_ONNX_ROOT`

## Release 打包

```sh
./scripts/package-release.zsh --model fire-red-ctc
```

打包脚本会生成 `dist/zime-版本-日期-模型-linux-x86_64.tar.gz`。包内只包含 `bin/`、`lib/sherpa-onnx/`、`models/` 和 `install-bundle.zsh`；IBus component 和用户 systemd service 由部署脚本根据解压路径生成。

解压后在目录里运行：

```sh
./install-bundle.zsh
```

## 卸载

卸载 Zime component、用户服务、模型、配置和项目内语音缓存：

```sh
./scripts/uninstall.zsh --yes
```

保留项目内模型缓存：

```sh
./scripts/uninstall.zsh --yes --keep-project-cache
```

卸载脚本不会卸载通过 apt 安装的系统依赖。

## 构建边界

- `./scripts/build.zsh` 默认只构建 `zime-ibus`，不依赖 sherpa-onnx。
- `zig build -Dvoice=true` 才会额外构建 `zime-voice`。
- `-Dvoice=true` 需要 `SHERPA_ONNX_ROOT` 指向 sherpa-onnx shared-lib 安装目录。

## 隐私说明

`zime-voice` 本地运行。音频只会临时录到当前用户 runtime 目录下的 wav 文件，识别完成后删除。Zime 不上传音频。启用 Ollama 纠错时，识别文本只会发送到配置的 Ollama 地址，默认是本机。
