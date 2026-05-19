# Zime 架构说明

[返回 README](../README.zh-CN.md)

## 整体架构

```text
GNOME Shell / GTK / 应用程序
        |
        v
GNOME 输入源配置
        |
        v
IBus daemon 和 registry
        |
        v
Zime 的 IBus component XML
        |
        v
zig-out/bin/zime-ibus
        |
        v
librime session API
        |
        v
rime-ice 拼音方案和词库
```

对应到仓库里的文件：

- `src/main.zig`：Zime 的主程序，实现 IBus engine。
- `src/zime_ffi.h`：最小化 C FFI 边界，只声明需要用到的 GLib、IBus、librime API。
- `share/ibus/component/zime.xml.in`：IBus component 模板，安装后变成 `/usr/share/ibus/component/zime.xml`。
- `rime/default.custom.yaml`：Zime 默认的 Rime 自定义配置，选择 `rime_ice`。
- `scripts/install-rime-ice.zsh`：安装 rime-ice 到当前用户的 Zime Rime 配置目录。
- `scripts/install-user.zsh`：构建二进制、安装 IBus component、刷新 IBus registry cache。
- `scripts/install-voice.zsh`：安装 sherpa-onnx、所选语音模型和 `zime-voice` 用户服务。
- `scripts/package-release.zsh`：打包含运行时二进制和模型文件的最小本机 release。
- `scripts/debug.zsh`：前台运行 engine，方便看日志和调试。

## 为什么选择这套架构

### 1. GNOME/Wayland 下优先选 IBus

GNOME 在 Wayland 会话里天然集成 IBus。把 Zime 做成 IBus engine 后，GNOME 设置里的输入源、`Super + Space` 切换、GTK 应用输入框、Wayland 应用输入路径都能走系统已有机制。

如果绕开 IBus 自己做 Wayland 输入协议或应用插件，需要处理 compositor、toolkit、焦点、候选窗、文本提交等很多平台细节。对个人输入法来说，这些工作量大，而且稳定性风险高。

所以 Zime 只实现 IBus engine 这一层，把桌面集成问题交给 GNOME + IBus。

### 2. 中文输入效果交给 Rime/librime

拼音输入法真正困难的部分不是“按键变文字”，而是：

- 拼音切分
- 候选生成
- 候选排序
- 词库和用户词频
- 中英文混输
- 标点、翻页、选择、回退
- 方案部署和长期维护

这些正是 Rime/librime 擅长的部分。Zime 复用 librime，避免从零重写中文输入引擎。

Zime 的 Zig 代码主要做桥接：

1. 从 IBus 收到按键。
2. 把按键传给 librime session。
3. 从 librime 读取待提交文本、预编辑文本和候选列表。
4. 调用 IBus API 更新应用里的输入状态。

### 3. 日常中文体验优先选 rime-ice

用户需求是“平常主要中文输入，体验和输入效果选最好的”。因此默认不做一堆方案选择，而是直接面向简体中文拼音日常使用选 rime-ice。

rime-ice 提供成熟的拼音方案和词库，Zime 只负责把它放到自己的 Rime 用户目录中，并让 librime 部署和加载它。当前会加载这些 librime 模块：

- `default`
- `lua`
- `octagram`
- `charcode`

这样可以兼容 rime-ice 的常用能力。

### 4. Zig 只写平台前端，不写输入算法

Zig 适合写一个小而清晰的本机前端：

- 生成原生二进制。
- 方便直接调试。
- 运行时依赖少。
- 和 C ABI 交互直接。

同时，Zime 没有让 Zig 承担中文输入算法。算法、词库、方案、用户词频都交给 Rime。这样架构边界更清楚：Zig 管平台和生命周期，Rime 管输入质量。

### 5. FFI 选择最小声明，而不是完整翻译 GLib/IBus

GLib/IBus 的头文件宏很多，完整 `translate-c` 容易受到版本和宏展开影响。Zime 使用 `src/zime_ffi.h` 手写最小声明，只暴露实际用到的 API。

这样做的好处是：

- Zig 编译更稳定。
- 绑定代码更容易读。
- API 表面积小，出问题更容易定位。

代价是以后如果要用更多 IBus 能力，需要在 `zime_ffi.h` 里继续补声明。

## 运行时流程

### 启动

1. GNOME 输入源里启用 `ibus/zime`。
2. IBus registry 找到 `/usr/share/ibus/component/zime.xml`。
3. IBus 根据 XML 启动 `zig-out/bin/zime-ibus --ibus`。
4. Zime 连接 `ibus-daemon`。
5. Zime 请求 D-Bus 名称 `im.zime.Zime`。
6. Zime 初始化 librime，并配置用户数据目录、共享数据目录和日志目录。

### 输入

1. 应用把按键事件交给 IBus。
2. IBus 调用 Zime 的 `process-key-event`。
3. Zime 把 keyval 和 modifier 转给 `RimeApi.process_key`。
4. librime 更新当前 session 状态。
5. Zime 读取 commit、preedit、menu。
6. 如果有 commit，Zime 调用 `ibus_engine_commit_text`。
7. 如果还在组词，Zime 调用 IBus preedit 和 lookup table API 显示拼音串和候选。

### 每个输入上下文

每个 IBus engine instance 有自己的状态：

- 一个 `RimeSessionId`
- 一个 `IBusLookupTable`

这样不同应用、不同输入框的组合状态不会互相污染。

## 目录和数据

Zime 把可变数据放在用户目录，便于调试和清理：

- Rime 用户数据：`${XDG_CONFIG_HOME:-$HOME/.config}/zime/rime`
- Rime 日志：`${XDG_CACHE_HOME:-$HOME/.cache}/zime/rime-logs`
- Rime 共享数据：默认 `/usr/share/rime-data`

IBus component XML 默认安装到系统目录：

```text
/usr/share/ibus/component/zime.xml
```

这是因为当前 Debian/GNOME 的 IBus registry cache 实际观察的是系统 component 目录。只把 XML 放在 `~/.local/share/ibus/component` 时，GNOME 设置可能搜不到 Zime。

注意：系统目录里只放一个很小的 component XML。Zime 二进制、Rime 配置、日志和词库仍然在当前用户环境里。
