# Zime 语音纠错实验记录

[返回中文 README](README.zh-CN.md)

这份记录用于保留本地 LLM 语音纠错实验的结论。目标是在 ASR 识别后、文本上屏前自动修正常见错别字和漏字。

结论先写清楚：`ChineseErrorCorrector3-4B-GGUF` 不适合作为 Zime 的默认语音输入链路；`Qwen3-4B-Instruct-2507 Q4_K_M` 初测更稳，可以继续作为可选 Ollama 纠错试用，但日常输入仍应默认关闭。

## 实验目标

输入法场景需要的是保守纠错：

- 可以修正明确错别字，比如 `漏子` -> `漏字`。
- 不能掉句、删词、改写语义。
- 宁可不改，也不能误改。
- 延迟要足够低，不能明显拖慢松开 Alt 后的上屏。

因此我们测试了一层 Ollama 纠错：

```text
ASR 识别结果
  -> Zime 清洗文本和标点
  -> Zime 内置 Ollama /api/generate 调用
  -> Zime guard 校验
  -> commit_text
```

## 测试模型

### ChineseErrorCorrector3-4B-GGUF

- Ollama 模型：`hf.co/mradermacher/ChineseErrorCorrector3-4B-GGUF:Q4_K_M`
- 大小：约 2.5GB
- 运行方式：Ollama 本地 HTTP API

最初尝试直接用 `ollama run`，发现会输出 spinner 控制字符，并且容易重复生成。后来改为由 `zime-voice` 直接调用 Ollama HTTP API，限制 `num_predict`，只取必要句数，再由 Zime 做保护校验。

### ChineseErrorCorrector4-4B

- HF 模型：`twnlp/ChineseErrorCorrector4-4B`
- 状态：2026-05-19 可见，较新
- 当前问题：公开仓库是 BF16 safetensors，未找到可直接给 Ollama 用的 GGUF 量化版
- 本机限制：当前磁盘空间不足以下载原始权重并本地量化

因此本轮没有实际接入 `ChineseErrorCorrector4-4B`。

### Qwen3-4B-Instruct-2507 Q4_K_M

- Ollama 模型：`qwen3:4b-instruct-2507-q4_K_M`
- 大小：约 2.5GB
- 运行方式：Ollama 本地 HTTP API
- 状态：2026-05-19 已下载并完成短句测试

选择这个模型的原因是它是文本 Instruct 模型，不是视觉语言模型，也不是默认 thinking 取向的通用 Qwen3 标签。对输入法后处理来说，更需要稳定遵循“只做最小纠错”的指令。

## 接入命令

启用实验纠错：

```sh
./scripts/install-voice.zsh \
  --model qwen3-asr \
  --with-correction \
  --correction-timeout-ms 8000
```

当前默认使用 `qwen3:4b-instruct-2507-q4_K_M`。如果要临时切换其它 Ollama 模型，可以用环境变量：

```sh
ZIME_VOICE_CORRECTION_OLLAMA_MODEL=qwen3:4b-instruct-2507-q4_K_M \
./scripts/install-voice.zsh \
  --model qwen3-asr \
  --with-correction \
  --correction-timeout-ms 8000
```

打开纠错日志：

```sh
./scripts/install-voice.zsh \
  --model qwen3-asr \
  --with-correction \
  --correction-timeout-ms 8000 \
  --correction-debug
```

查看日志：

```sh
journalctl --user -u zime-voice.service -f -o cat
```

关闭纠错：

```sh
./scripts/install-voice.zsh \
  --model qwen3-asr \
  --no-correction
```

## 有效样例

以下样例在 `ChineseErrorCorrector3-4B-GGUF` 和 `Qwen3-4B-Instruct-2507 Q4_K_M` 上都能修正或保持稳定：

```text
对待每一项工作都要一丝不够。
-> 对待每一项工作都要一丝不苟。
```

```text
这个输入法的语音识别有时候会漏子。
-> 这个输入法的语音识别有时候会漏字。
```

```text
明天我们在九点半开个短会，然后同步一下项目近度。
-> 明天我们在九点半开个短会，然后同步一下项目进度。
```

这些结果说明模型确实能修一些常见错别字。

`Qwen3-4B-Instruct-2507 Q4_K_M` 额外通过了以下保护样例，没有删句或误改：

```text
你来自哪里？我来自那个东北呀。
-> 你来自哪里？我来自那个东北呀。
```

```text
今天把release打包脚本和安装脚本都测一下。
-> 今天把release打包脚本和安装脚本都测一下。
```

```text
请把这个pr的说明改成中文，不要改代码。
-> 请把这个pr的说明改成中文，不要改代码。
```

## 失败样例

真实语音链路中出现过掉句：

```text
input="你来自哪里？我来自那个东北呀。"
output="我来自那个东北呀。"
```

这个结果不可接受。它丢掉了第一句 `你来自哪里？`，属于语义级误改。

还观察到过模型重复生成，需要后处理截断：

```text
对待每一项工作都要一丝不苟。对待每一项工作都要一丝不够。对待每一项工作都要一丝...
```

## 已加保护

Zime 侧加了保护：

- 输出为空，回退原文。
- 输出多行，回退原文。
- 输出明显过长，回退原文。
- 输入有多句，输出不能少句。
- 输入有问号，输出不能丢问号。
- 较长输入输出不能缩短到原文 75% 以下。

这些规则能拦住一部分坏结果，但不能证明生成式模型足够安全。只要模型有概率掉信息，就不能默认上屏。

## 当前判断

`ChineseErrorCorrector3-4B-GGUF` 不适合作为默认语音输入纠错层。

主要原因：

- 它是生成式纠错，不是最小编辑模型。
- 它可能删除口语词、前半句或它认为不重要的信息。
- 它可能把纠错任务变成改写任务。
- 它需要额外 guard 才能勉强安全，但 guard 越严格，实际生效越少。
- 输入法上屏链路不能接受这种误删风险。

保留价值：

- 内置 Ollama HTTP API 纠错链路是可用的。
- 这条链路可作为后续模型测试脚手架。
- 对“明确错别字”的修复方向有价值，但需要更保守的模型。

`Qwen3-4B-Instruct-2507 Q4_K_M` 的初测结论更好：

- 能修正常见错别字。
- 对无明确错误的短句更倾向原样输出。
- 初测没有复现 `ChineseErrorCorrector3-4B-GGUF` 的掉句问题。

但它仍是生成式 LLM，不能直接视为安全默认链路。后续需要继续观察真实语音日志里的误改率、延迟和是否会对专有名词做不必要改写。

## 后续方向

更适合输入法的方案应该优先考虑：

- 个人词典和确定性替换规则。
- ASR 模型自己的热词、上下文和语言 hint。
- CSC/序列标注类模型，而不是生成式 LLM。
- 可以证明“只做小幅编辑”的 ONNX/PyTorch 模型。

生成式 LLM 可以继续作为离线润色或手动触发的实验功能，不应默认挂在每次语音上屏前。
