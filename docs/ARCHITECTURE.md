# Zime Architecture

[Back to README](../README.md)

## Overview

```text
GNOME Shell / GTK / apps
        |
        v
GNOME input-source settings
        |
        v
IBus daemon and registry
        |
        v
Zime IBus component XML
        |
        v
zig-out/bin/zime-ibus
        |
        v
librime session API
        |
        v
rime-ice schema and dictionaries
```

The runtime pieces are:

- `zime-ibus`: the Zig binary that implements a minimal IBus engine.
- `share/ibus/component/zime.xml.in`: the IBus component descriptor installed as `/usr/share/ibus/component/zime.xml`.
- `src/zime_ffi.h`: a small C FFI boundary for the IBus, GLib, and librime APIs used by the engine.
- `librime`: the reusable conversion engine. Zime sends key events into a Rime session and reads commit text, preedit text, and candidates back out.
- `rime-ice`: the daily-use Pinyin schema and dictionary set.
- `zime-voice`: an optional local service for offline speech recognition.
- `scripts/install-voice.zsh`: installs sherpa-onnx, the selected voice model, and the user `zime-voice` service.
- `scripts/package-release.zsh`: builds a minimal local release bundle with runtime binaries and model files.

## Why This Architecture

GNOME on Wayland already integrates with IBus. Building Zime as an IBus engine means normal GNOME input-source switching, GTK text fields, and Wayland apps can use it without a custom compositor protocol or app-side plugin.

Rime/librime is used for the hard input-method work: segmentation, conversion, candidate ranking, schema behavior, user dictionary learning, and deployment. This keeps the Zig code focused on the platform bridge instead of reimplementing a Chinese input engine.

rime-ice is selected as the default Pinyin setup because this project is aimed at daily Simplified Chinese typing quality, not at supporting many schemas. Zime loads the librime modules needed by rime-ice, including `lua`, `octagram`, and `charcode`.

Zig is used for the frontend because the wanted code surface is small, native, and easy to debug locally. The FFI header is deliberately minimal instead of translating all GLib/IBus headers, which keeps builds predictable with current Zig.

Fcitx5 can remain installed, but the active GNOME session should not let Fcitx5 and IBus both manage input. Zime is an IBus engine, so the stable setup is: IBus owns the session, and Fcitx5/KIMPanel autostart is disabled.

## Input Flow

1. GNOME activates the `ibus/zime` input source.
2. IBus starts `zig-out/bin/zime-ibus --ibus` from the component XML.
3. Zime connects to `ibus-daemon`, requests the bus name `im.zime.Zime`, and creates IBus engine instances on demand.
4. Each engine instance owns one librime session and one IBus lookup table.
5. `process-key-event` forwards key events into `RimeApi.process_key`.
6. Zime pulls pending commit text from librime and commits it through IBus.
7. Zime converts librime preedit and candidate menu state into IBus preedit text and lookup-table updates.

## Paths

- Rime user data: `${XDG_CONFIG_HOME:-$HOME/.config}/zime/rime`
- Rime logs: `${XDG_CACHE_HOME:-$HOME/.cache}/zime/rime-logs`
- Rime shared data: `/usr/share/rime-data` by default
- IBus component: `/usr/share/ibus/component/zime.xml`

The IBus component XML is installed to the system component directory because this Debian/GNOME setup observes the system registry cache reliably. Zime binaries, Rime config, logs, and dictionaries still live in the user environment.
