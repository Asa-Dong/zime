const std = @import("std");

const c = @cImport({
    @cInclude("zime_ffi.h");
});

const app_name = "zime";
const engine_name = "zime";
const bus_name = "im.zime.Zime";
const version = "1.0.0";

const default_shared_data_dir = "/usr/share/rime-data";
const state_key = "zime-engine-state";
const gtrue: c.gboolean = 1;
const gfalse: c.gboolean = 0;
const rime_true: c.Bool = 1;
const rime_false: c.Bool = 0;
const voice_min_recording_us: c.gint64 = 700 * 1000;
const max_context_bytes = 2048;
const max_hotwords_bytes = 2048;
const max_hotword_term_bytes = 96;

var rime_api: [*c]c.RimeApi = null;
var next_engine_id: c.guint = 0;
var rime_modules = [_][*c]const u8{
    "default",
    "lua",
    "octagram",
    "charcode",
    null,
};

const RimePlugin = struct {
    module: [*:0]const u8,
    library: [*:0]const u8,
};

const rime_plugins = [_]RimePlugin{
    .{ .module = "lua", .library = "librime-lua.so" },
    .{ .module = "octagram", .library = "librime-octagram.so" },
    .{ .module = "charcode", .library = "librime-charcode.so" },
};

const rime_plugin_dirs = [_][]const u8{
    "/usr/lib/x86_64-linux-gnu/rime-plugins",
    "/usr/lib/aarch64-linux-gnu/rime-plugins",
    "/usr/lib/rime-plugins",
    "/usr/lib64/rime-plugins",
    "/usr/local/lib/rime-plugins",
};

const RuntimePaths = struct {
    user_data_dir: [:0]u8,
    shared_data_dir: [:0]u8,
    log_dir: [:0]u8,
};

const EngineState = struct {
    session_id: c.RimeSessionId = 0,
    voice_recording: bool = false,
    voice_request_id: u64 = 0,
    voice_started_at_us: c.gint64 = 0,
    shift_toggle_pending: bool = false,
    shift_toggle_keyval: c.guint = 0,
    surrounding_text: ?[:0]u8 = null,
    recent_commit_text: ?[:0]u8 = null,
};

const VoiceReply = struct {
    event: []u8,
    text: ?[]u8 = null,
    message: ?[]u8 = null,

    fn deinit(self: *VoiceReply, allocator: std.mem.Allocator) void {
        allocator.free(self.event);
        if (self.text) |text| allocator.free(text);
        if (self.message) |message| allocator.free(message);
    }
};

const VoiceReplyJson = struct {
    event: []const u8,
    request_id: ?[]const u8 = null,
    text: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

const VoiceWorkerInput = struct {
    engine: ?*c.IBusEngine,
    request_id: u64,
    hotwords: ?[:0]u8 = null,
};

const VoiceIdleResult = struct {
    engine: ?*c.IBusEngine,
    request_id: u64,
    text: ?[:0]u8 = null,
    message: ?[:0]u8 = null,
};

pub fn main() !void {
    const allocator = std.heap.c_allocator;

    const paths = try makeRuntimePaths(allocator);
    defer allocator.free(paths.user_data_dir);
    defer allocator.free(paths.shared_data_dir);
    defer allocator.free(paths.log_dir);

    try ensureDir(paths.user_data_dir);
    try ensureDir(paths.log_dir);

    c.ibus_init();
    const bus = c.ibus_bus_new();
    if (bus == null or c.ibus_bus_is_connected(bus) == 0) {
        fatal("not connected to ibus-daemon", .{});
    }
    _ = c.g_object_ref_sink(bus);
    defer c.g_object_unref(bus);

    _ = connect(bus, "disconnected", onBusDisconnected, null);

    rime_api = c.rime_get_api();
    if (rime_api == null) {
        fatal("librime did not return an API table", .{});
    }

    loadRimePlugins(allocator);

    var traits = rimeTraits(paths);
    if (rime_api.*.setup) |setup| setup(&traits);
    if (rime_api.*.initialize) |initialize| initialize(&traits);
    if (rime_api.*.start_maintenance) |start_maintenance| {
        _ = start_maintenance(rime_false);
    }

    const factory = c.ibus_factory_new(c.ibus_bus_get_connection(bus));
    if (factory == null) {
        fatal("failed to create IBus factory", .{});
    }
    _ = c.g_object_ref_sink(factory);
    defer c.g_object_unref(factory);

    _ = connect(factory, "create-engine", onCreateEngine, null);

    if (c.ibus_bus_request_name(bus, bus_name, 0) == 0) {
        fatal("failed to request IBus bus name '{s}'", .{bus_name});
    }

    std.log.info("Zime is running: user_data_dir={s}, shared_data_dir={s}", .{
        paths.user_data_dir,
        paths.shared_data_dir,
    });

    c.ibus_main();

    if (rime_api.*.finalize) |finalize| finalize();
}

fn makeRuntimePaths(allocator: std.mem.Allocator) !RuntimePaths {
    var owned_config_base: ?[:0]u8 = null;
    const config_base: []const u8 = cstrEnv("XDG_CONFIG_HOME") orelse blk: {
        const home = cstrEnv("HOME") orelse ".";
        owned_config_base = try std.fmt.allocPrintSentinel(allocator, "{s}/.config", .{home}, 0);
        break :blk owned_config_base.?;
    };
    defer if (owned_config_base) |base| allocator.free(base);

    var owned_cache_base: ?[:0]u8 = null;
    const cache_base: []const u8 = cstrEnv("XDG_CACHE_HOME") orelse blk: {
        const home = cstrEnv("HOME") orelse ".";
        owned_cache_base = try std.fmt.allocPrintSentinel(allocator, "{s}/.cache", .{home}, 0);
        break :blk owned_cache_base.?;
    };
    defer if (owned_cache_base) |base| allocator.free(base);

    const user_dir = if (cstrEnv("ZIME_RIME_USER_DIR")) |dir|
        try allocator.dupeZ(u8, dir)
    else
        try std.fmt.allocPrintSentinel(allocator, "{s}/zime/rime", .{config_base}, 0);

    const shared_dir = if (cstrEnv("ZIME_RIME_SHARED_DIR")) |dir|
        try allocator.dupeZ(u8, dir)
    else
        try allocator.dupeZ(u8, default_shared_data_dir);

    const log_dir = if (cstrEnv("ZIME_RIME_LOG_DIR")) |dir|
        try allocator.dupeZ(u8, dir)
    else
        try std.fmt.allocPrintSentinel(allocator, "{s}/zime/rime-logs", .{cache_base}, 0);

    return .{
        .user_data_dir = user_dir,
        .shared_data_dir = shared_dir,
        .log_dir = log_dir,
    };
}

fn rimeTraits(paths: RuntimePaths) c.RimeTraits {
    var traits: c.RimeTraits = std.mem.zeroes(c.RimeTraits);
    rimeStructInit(c.RimeTraits, &traits);
    traits.shared_data_dir = paths.shared_data_dir.ptr;
    traits.user_data_dir = paths.user_data_dir.ptr;
    traits.distribution_name = "Zime";
    traits.distribution_code_name = app_name;
    traits.distribution_version = version;
    traits.app_name = "rime.zime";
    traits.modules = &rime_modules;
    traits.log_dir = paths.log_dir.ptr;
    return traits;
}

fn loadRimePlugins(allocator: std.mem.Allocator) void {
    plugin_loop: for (rime_plugins) |plugin| {
        if (rime_api.*.find_module) |find_module| {
            if (find_module(plugin.module) != null) continue :plugin_loop;
        }

        if (tryLoadRimePlugin(plugin.library)) continue :plugin_loop;

        if (cstrEnv("ZIME_RIME_PLUGIN_DIR")) |dir| {
            if (tryLoadRimePluginFromDir(allocator, dir, plugin.library)) continue :plugin_loop;
        }

        for (rime_plugin_dirs) |dir| {
            if (tryLoadRimePluginFromDir(allocator, dir, plugin.library)) continue :plugin_loop;
        }

        std.log.warn("could not load Rime plugin '{s}'; install the matching librime plugin package or set ZIME_RIME_PLUGIN_DIR", .{
            std.mem.span(plugin.library),
        });
    }
}

fn tryLoadRimePlugin(library: [*:0]const u8) bool {
    _ = c.dlerror();
    const flags = c.RTLD_NOW | c.RTLD_GLOBAL;
    return c.dlopen(library, flags) != null;
}

fn tryLoadRimePluginFromDir(
    allocator: std.mem.Allocator,
    dir: []const u8,
    library: [*:0]const u8,
) bool {
    const path = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{
        dir,
        std.mem.span(library),
    }, 0) catch return false;
    defer allocator.free(path);
    return tryLoadRimePlugin(path.ptr);
}

fn rimeStructInit(comptime T: type, value: *T) void {
    value.* = std.mem.zeroes(T);
    value.data_size = @intCast(@sizeOf(T) - @sizeOf(@TypeOf(value.data_size)));
}

fn ensureDir(path: [:0]const u8) !void {
    if (c.g_mkdir_with_parents(path.ptr, 0o700) != 0) {
        return error.MakeDirectoryFailed;
    }
}

fn cstrEnv(name: [*:0]const u8) ?[]const u8 {
    const value = c.getenv(name);
    if (value == null or value[0] == 0) return null;
    return std.mem.span(value);
}

fn connect(
    instance: ?*anyopaque,
    signal: [*:0]const u8,
    comptime callback: anytype,
    data: ?*anyopaque,
) c.gulong {
    return connectWithFlags(instance, signal, callback, data, 0);
}

fn connectAfter(
    instance: ?*anyopaque,
    signal: [*:0]const u8,
    comptime callback: anytype,
    data: ?*anyopaque,
) c.gulong {
    return connectWithFlags(instance, signal, callback, data, c.G_CONNECT_AFTER);
}

fn connectWithFlags(
    instance: ?*anyopaque,
    signal: [*:0]const u8,
    comptime callback: anytype,
    data: ?*anyopaque,
    flags: c.GConnectFlags,
) c.gulong {
    return c.g_signal_connect_data(
        instance,
        signal,
        @as(c.GCallback, @ptrCast(&callback)),
        data,
        null,
        flags,
    );
}

fn onBusDisconnected(_: ?*c.IBusBus, _: c.gpointer) callconv(.c) void {
    std.log.warn("ibus-daemon disconnected, quitting", .{});
    c.ibus_quit();
}

fn onCreateEngine(
    factory: ?*c.IBusFactory,
    requested_name: [*c]const c.gchar,
    _: c.gpointer,
) callconv(.c) ?*c.IBusEngine {
    const requested = if (requested_name == null) "" else std.mem.span(requested_name);
    if (!std.mem.eql(u8, requested, engine_name)) {
        return null;
    }

    next_engine_id += 1;
    var object_path_buf: [128]u8 = undefined;
    const object_path = std.fmt.bufPrintZ(
        &object_path_buf,
        "/org/freedesktop/IBus/Engine/zime_{d}",
        .{next_engine_id},
    ) catch return null;

    const connection = c.ibus_service_get_connection(@ptrCast(factory));
    const engine = c.ibus_engine_new(engine_name, object_path.ptr, connection);
    if (engine == null) return null;

    const allocator = std.heap.c_allocator;
    const state = allocator.create(EngineState) catch return null;
    state.* = .{};
    createSession(state);

    c.g_object_set_data_full(
        @ptrCast(engine),
        state_key,
        state,
        destroyEngineState,
    );

    _ = connect(engine, "process-key-event", onProcessKeyEvent, null);
    _ = connect(engine, "focus-in", onFocusIn, null);
    _ = connect(engine, "focus-out", onFocusOut, null);
    _ = connect(engine, "reset", onReset, null);
    _ = connect(engine, "enable", onEnable, null);
    _ = connect(engine, "disable", onDisable, null);
    _ = connect(engine, "set-surrounding-text", onSetSurroundingText, null);
    _ = connect(engine, "page-up", onPageUp, null);
    _ = connect(engine, "page-down", onPageDown, null);
    _ = connect(engine, "cursor-up", onCursorUp, null);
    _ = connect(engine, "cursor-down", onCursorDown, null);
    _ = connect(engine, "candidate-clicked", onCandidateClicked, null);
    _ = connect(engine, "property-activate", onPropertyActivate, null);

    std.log.info("created IBus engine instance {d}", .{next_engine_id});
    return engine;
}

fn destroyEngineState(data: c.gpointer) callconv(.c) void {
    const state: *EngineState = @ptrCast(@alignCast(data));
    destroySession(state);
    if (state.surrounding_text) |text| std.heap.c_allocator.free(text);
    if (state.recent_commit_text) |text| std.heap.c_allocator.free(text);
    std.heap.c_allocator.destroy(state);
}

fn onProcessKeyEvent(
    engine: ?*c.IBusEngine,
    keyval: c.guint,
    _: c.guint,
    modifiers: c.guint,
    _: c.gpointer,
) callconv(.c) c.gboolean {
    const state = stateFromEngine(engine) orelse return gfalse;

    if (state.voice_recording and isVoiceComboKey(keyval, modifiers)) {
        cancelVoiceInput(state);
        c.ibus_engine_hide_auxiliary_text(engine);
        return gfalse;
    }

    if (!isShiftKey(keyval) and state.shift_toggle_pending and (modifiers & c.IBUS_RELEASE_MASK) == 0) {
        clearShiftToggle(state);
    }

    if ((modifiers & (c.IBUS_SUPER_MASK | c.IBUS_MOD4_MASK)) != 0) {
        return gfalse;
    }

    if (isVoiceHotkey(keyval, modifiers)) {
        handleVoiceHotkey(engine, state, modifiers);
        return gtrue;
    }

    if (isVoiceKey(keyval)) {
        return gfalse;
    }

    if (isShiftKey(keyval)) {
        return handleShiftToggleKey(engine, state, keyval, modifiers);
    }

    if ((modifiers & c.IBUS_RELEASE_MASK) != 0) {
        return gfalse;
    }

    ensureSession(state);

    const mask = modifiers & (c.IBUS_RELEASE_MASK | c.IBUS_LOCK_MASK | c.IBUS_SHIFT_MASK | c.IBUS_CONTROL_MASK | c.IBUS_MOD1_MASK);
    const handled = if (rime_api.*.process_key) |process_key|
        process_key(state.session_id, @intCast(keyval), @intCast(mask))
    else
        gfalse;

    updateEngine(engine, state);
    return handled;
}

fn onFocusIn(engine: ?*c.IBusEngine, _: c.gpointer) callconv(.c) void {
    const state = stateFromEngine(engine) orelse return;
    ensureSession(state);
    requestSurroundingText(engine);
    refreshEngine(engine, state);
}

fn onFocusOut(engine: ?*c.IBusEngine, _: c.gpointer) callconv(.c) void {
    const state = stateFromEngine(engine) orelse return;
    clearShiftToggle(state);
    cancelVoiceInput(state);
}

fn onReset(engine: ?*c.IBusEngine, _: c.gpointer) callconv(.c) void {
    const state = stateFromEngine(engine) orelse return;
    clearShiftToggle(state);
    cancelVoiceInput(state);
    if (state.session_id != 0) {
        if (rime_api.*.clear_composition) |clear_composition| {
            clear_composition(state.session_id);
        }
    }
    hideAll(engine);
}

fn onEnable(engine: ?*c.IBusEngine, _: c.gpointer) callconv(.c) void {
    const state = stateFromEngine(engine) orelse return;
    ensureSession(state);
    requestSurroundingText(engine);
    refreshEngine(engine, state);
}

fn onDisable(engine: ?*c.IBusEngine, _: c.gpointer) callconv(.c) void {
    const state = stateFromEngine(engine) orelse return;
    clearShiftToggle(state);
    cancelVoiceInput(state);
    destroySession(state);
    hideAll(engine);
}

fn onSetSurroundingText(
    engine: ?*c.IBusEngine,
    text: ?*c.IBusText,
    cursor_pos: c.guint,
    _: c.guint,
    _: c.gpointer,
) callconv(.c) void {
    const state = stateFromEngine(engine) orelse return;
    const raw = if (text == null) null else c.ibus_text_get_text(text);
    if (raw == null) {
        replaceStateText(&state.surrounding_text, null);
        return;
    }
    updateSurroundingText(state, std.mem.span(raw), cursor_pos);
}

fn requestSurroundingText(engine: ?*c.IBusEngine) void {
    c.ibus_engine_get_surrounding_text(engine, null, null, null);
}

fn isShiftKey(keyval: c.guint) bool {
    return keyval == c.IBUS_KEY_Shift_L or keyval == c.IBUS_KEY_Shift_R;
}

fn hasOnlyShiftToggleModifiers(modifiers: c.guint) bool {
    const forbidden = c.IBUS_CONTROL_MASK | c.IBUS_MOD1_MASK | c.IBUS_SUPER_MASK | c.IBUS_MOD4_MASK;
    return (modifiers & forbidden) == 0;
}

fn handleShiftToggleKey(engine: ?*c.IBusEngine, state: *EngineState, keyval: c.guint, modifiers: c.guint) c.gboolean {
    if (!hasOnlyShiftToggleModifiers(modifiers)) {
        clearShiftToggle(state);
        return gfalse;
    }

    if ((modifiers & c.IBUS_RELEASE_MASK) == 0) {
        state.shift_toggle_pending = true;
        state.shift_toggle_keyval = keyval;
        return gfalse;
    }

    const should_toggle = state.shift_toggle_pending and state.shift_toggle_keyval == keyval;
    clearShiftToggle(state);
    if (!should_toggle) return gfalse;

    toggleAsciiMode(engine, state);
    return gfalse;
}

fn clearShiftToggle(state: *EngineState) void {
    state.shift_toggle_pending = false;
    state.shift_toggle_keyval = 0;
}

fn isVoiceHotkey(keyval: c.guint, modifiers: c.guint) bool {
    return isVoiceKey(keyval) and hasOnlyVoiceModifiers(modifiers);
}

fn isVoiceKey(keyval: c.guint) bool {
    return keyval == c.IBUS_KEY_Alt_L or keyval == c.IBUS_KEY_Alt_R;
}

fn hasOnlyVoiceModifiers(modifiers: c.guint) bool {
    const forbidden = c.IBUS_SHIFT_MASK | c.IBUS_CONTROL_MASK | c.IBUS_SUPER_MASK | c.IBUS_MOD4_MASK;
    return (modifiers & forbidden) == 0;
}

fn isVoiceComboKey(keyval: c.guint, modifiers: c.guint) bool {
    if (isVoiceKey(keyval)) return false;
    return (modifiers & c.IBUS_MOD1_MASK) != 0;
}

fn handleVoiceHotkey(engine: ?*c.IBusEngine, state: *EngineState, modifiers: c.guint) void {
    if ((modifiers & c.IBUS_RELEASE_MASK) != 0) {
        stopVoiceInput(engine, state);
    } else {
        startVoiceInput(engine, state);
    }
}

fn startVoiceInput(engine: ?*c.IBusEngine, state: *EngineState) void {
    if (state.voice_recording) return;
    if (state.session_id != 0) {
        if (rime_api.*.clear_composition) |clear_composition| {
            clear_composition(state.session_id);
        }
    }
    hideAll(engine);

    state.voice_request_id +%= 1;
    const request_id = state.voice_request_id;

    var reply = sendVoiceStartCommand(std.heap.c_allocator, request_id) catch |err| {
        showVoiceError(engine, @errorName(err));
        return;
    };
    defer reply.deinit(std.heap.c_allocator);

    if (std.mem.eql(u8, reply.event, "error")) {
        showVoiceError(engine, reply.message orelse "start failed");
        return;
    }
    if (!std.mem.eql(u8, reply.event, "started")) {
        showVoiceError(engine, "start failed");
        return;
    }

    state.voice_recording = true;
    state.voice_started_at_us = c.g_get_monotonic_time();
    showAuxiliary(engine, "Voice: listening...");
}

fn sendVoiceStartCommand(allocator: std.mem.Allocator, request_id: u64) !VoiceReply {
    var reply = try sendVoiceCommand(allocator, "start", request_id);
    if (std.mem.eql(u8, reply.event, "error") and isRecordingAlreadyActive(reply.message)) {
        reply.deinit(allocator);
        var cancel_reply = sendVoiceCommand(allocator, "cancel", request_id) catch null;
        if (cancel_reply) |*cancelled| cancelled.deinit(allocator);
        return sendVoiceCommand(allocator, "start", request_id);
    }
    return reply;
}

fn isRecordingAlreadyActive(message: ?[]const u8) bool {
    const text = message orelse return false;
    return std.mem.eql(u8, text, "recording already active");
}

fn cancelVoiceInput(state: *EngineState) void {
    if (!state.voice_recording) return;
    state.voice_recording = false;
    state.voice_started_at_us = 0;
    var reply = sendVoiceCommand(std.heap.c_allocator, "cancel", state.voice_request_id) catch return;
    reply.deinit(std.heap.c_allocator);
}

fn stopVoiceInput(engine: ?*c.IBusEngine, state: *EngineState) void {
    if (!state.voice_recording) return;
    const elapsed_us = c.g_get_monotonic_time() - state.voice_started_at_us;
    if (elapsed_us < voice_min_recording_us) {
        cancelVoiceInput(state);
        c.ibus_engine_hide_auxiliary_text(engine);
        return;
    }
    state.voice_recording = false;
    state.voice_started_at_us = 0;
    showAuxiliary(engine, "Voice: recognizing...");

    const input = std.heap.c_allocator.create(VoiceWorkerInput) catch {
        showVoiceError(engine, "out of memory");
        return;
    };
    const hotwords = buildVoiceHotwords(std.heap.c_allocator, state) catch null;
    input.* = .{
        .engine = engine,
        .request_id = state.voice_request_id,
        .hotwords = hotwords,
    };
    if (engine != null) {
        _ = c.g_object_ref(engine);
    }

    const thread = std.Thread.spawn(.{}, voiceStopWorker, .{input}) catch |err| {
        if (engine != null) c.g_object_unref(engine);
        if (input.hotwords) |hotwords_text| std.heap.c_allocator.free(hotwords_text);
        std.heap.c_allocator.destroy(input);
        showVoiceError(engine, @errorName(err));
        return;
    };
    thread.detach();
}

fn voiceStopWorker(input: *VoiceWorkerInput) void {
    const allocator = std.heap.c_allocator;
    const result = allocator.create(VoiceIdleResult) catch {
        if (input.engine != null) c.g_object_unref(input.engine);
        allocator.destroy(input);
        return;
    };
    result.* = .{
        .engine = input.engine,
        .request_id = input.request_id,
    };

    var reply = sendVoiceCommandWithHotwords(allocator, "stop", input.request_id, input.hotwords) catch |err| {
        result.message = std.fmt.allocPrintSentinel(allocator, "Voice error: {s}", .{@errorName(err)}, 0) catch null;
        if (input.hotwords) |hotwords| allocator.free(hotwords);
        allocator.destroy(input);
        _ = c.g_idle_add_full(c.G_PRIORITY_DEFAULT, onVoiceResultIdle, result, destroyVoiceIdleResult);
        return;
    };
    defer reply.deinit(allocator);
    if (input.hotwords) |hotwords| allocator.free(hotwords);

    if (std.mem.eql(u8, reply.event, "final")) {
        if (reply.text) |text| {
            result.text = allocator.dupeZ(u8, text) catch null;
        }
    } else if (std.mem.eql(u8, reply.event, "error")) {
        result.message = std.fmt.allocPrintSentinel(allocator, "Voice error: {s}", .{reply.message orelse "recognition failed"}, 0) catch null;
    } else {
        result.message = std.fmt.allocPrintSentinel(allocator, "Voice error: unexpected event {s}", .{reply.event}, 0) catch null;
    }

    allocator.destroy(input);
    _ = c.g_idle_add_full(c.G_PRIORITY_DEFAULT, onVoiceResultIdle, result, destroyVoiceIdleResult);
}

fn onVoiceResultIdle(data: c.gpointer) callconv(.c) c.gboolean {
    const result: *VoiceIdleResult = @ptrCast(@alignCast(data));
    const state = stateFromEngine(result.engine) orelse return gfalse;
    if (state.voice_request_id != result.request_id) return gfalse;

    if (result.text) |text| {
        if (text.len > 0) {
            const ibus_text = c.ibus_text_new_from_string(text.ptr);
            if (ibus_text != null) {
                c.ibus_engine_commit_text(result.engine, ibus_text);
            }
            replaceStateText(&state.recent_commit_text, std.mem.span(text.ptr));
        }
        c.ibus_engine_hide_auxiliary_text(result.engine);
    } else if (result.message) |message| {
        showAuxiliary(result.engine, std.mem.span(message.ptr));
    } else {
        showVoiceError(result.engine, "empty recognition result");
    }
    return gfalse;
}

fn destroyVoiceIdleResult(data: c.gpointer) callconv(.c) void {
    const result: *VoiceIdleResult = @ptrCast(@alignCast(data));
    const allocator = std.heap.c_allocator;
    if (result.text) |text| allocator.free(text);
    if (result.message) |message| allocator.free(message);
    if (result.engine != null) c.g_object_unref(result.engine);
    allocator.destroy(result);
}

fn showAuxiliary(engine: ?*c.IBusEngine, message: []const u8) void {
    const allocator = std.heap.c_allocator;
    const z = allocator.dupeZ(u8, message) catch return;
    defer allocator.free(z);
    const text = c.ibus_text_new_from_string(z.ptr);
    if (text != null) {
        c.ibus_engine_update_auxiliary_text(engine, text, gtrue);
    }
}

fn showVoiceError(engine: ?*c.IBusEngine, message: []const u8) void {
    var buf: [256]u8 = undefined;
    const rendered = std.fmt.bufPrintZ(&buf, "Voice error: {s}", .{message}) catch "Voice error";
    const text = c.ibus_text_new_from_string(rendered.ptr);
    if (text != null) {
        c.ibus_engine_update_auxiliary_text(engine, text, gtrue);
    }
}

fn onPageUp(engine: ?*c.IBusEngine, _: c.gpointer) callconv(.c) void {
    sendRimeKey(engine, c.IBUS_KEY_Page_Up);
}

fn onPageDown(engine: ?*c.IBusEngine, _: c.gpointer) callconv(.c) void {
    sendRimeKey(engine, c.IBUS_KEY_Page_Down);
}

fn onCursorUp(engine: ?*c.IBusEngine, _: c.gpointer) callconv(.c) void {
    sendRimeKey(engine, c.IBUS_KEY_Up);
}

fn onCursorDown(engine: ?*c.IBusEngine, _: c.gpointer) callconv(.c) void {
    sendRimeKey(engine, c.IBUS_KEY_Down);
}

fn onCandidateClicked(
    engine: ?*c.IBusEngine,
    index: c.guint,
    _: c.guint,
    _: c.guint,
    _: c.gpointer,
) callconv(.c) void {
    const state = stateFromEngine(engine) orelse return;
    if (state.session_id == 0) return;

    var context: c.RimeContext = undefined;
    rimeStructInit(c.RimeContext, &context);
    if (rime_api.*.get_context == null or rime_api.*.free_context == null) return;
    if (rime_api.*.get_context.?(state.session_id, &context) == 0) return;
    defer _ = rime_api.*.free_context.?(&context);

    const absolute_index = @as(usize, @intCast(context.menu.page_no * context.menu.page_size)) + @as(usize, @intCast(index));
    if (rime_api.*.select_candidate) |select_candidate| {
        _ = select_candidate(state.session_id, absolute_index);
    } else if (rime_api.*.select_candidate_on_current_page) |select_on_page| {
        _ = select_on_page(state.session_id, index);
    }
    updateEngine(engine, state);
}

fn onPropertyActivate(
    engine: ?*c.IBusEngine,
    prop_name: [*c]const c.gchar,
    _: c.guint,
    _: c.gpointer,
) callconv(.c) void {
    const state = stateFromEngine(engine) orelse return;
    const name = if (prop_name == null) "" else std.mem.span(prop_name);
    if (std.mem.eql(u8, name, "InputMode")) {
        toggleAsciiMode(engine, state);
    }
}

fn toggleAsciiMode(engine: ?*c.IBusEngine, state: *EngineState) void {
    ensureSession(state);
    const ascii = if (rime_api.*.get_option) |get_option|
        get_option(state.session_id, "ascii_mode")
    else
        rime_false;
    if (rime_api.*.set_option) |set_option| {
        set_option(state.session_id, "ascii_mode", if (ascii == 0) rime_true else rime_false);
    }
    refreshEngine(engine, state);
}

fn sendRimeKey(engine: ?*c.IBusEngine, key: c.guint) void {
    const state = stateFromEngine(engine) orelse return;
    ensureSession(state);
    if (rime_api.*.process_key) |process_key| {
        _ = process_key(state.session_id, @intCast(key), 0);
    }
    refreshEngine(engine, state);
}

fn stateFromEngine(engine: ?*c.IBusEngine) ?*EngineState {
    const data = c.g_object_get_data(@ptrCast(engine), state_key);
    if (data == null) return null;
    return @ptrCast(@alignCast(data));
}

fn createSession(state: *EngineState) void {
    if (state.session_id != 0) return;
    if (rime_api.*.create_session) |create_session| {
        state.session_id = create_session();
    }
}

fn ensureSession(state: *EngineState) void {
    if (state.session_id == 0) {
        createSession(state);
        return;
    }
    if (rime_api.*.find_session) |find_session| {
        if (find_session(state.session_id) == 0) {
            state.session_id = 0;
            createSession(state);
        }
    }
}

fn destroySession(state: *EngineState) void {
    if (state.session_id == 0) return;
    if (rime_api.*.destroy_session) |destroy_session| {
        _ = destroy_session(state.session_id);
    }
    state.session_id = 0;
}

fn updateEngine(engine: ?*c.IBusEngine, state: *EngineState) void {
    if (state.session_id == 0) {
        hideAll(engine);
        return;
    }

    commitPendingText(engine, state);
    refreshEngine(engine, state);
}

fn refreshEngine(engine: ?*c.IBusEngine, state: *EngineState) void {
    if (state.session_id == 0) {
        hideAll(engine);
        return;
    }

    var context: c.RimeContext = undefined;
    rimeStructInit(c.RimeContext, &context);
    if (rime_api.*.get_context == null or rime_api.*.free_context == null) {
        hideAll(engine);
        return;
    }
    if (rime_api.*.get_context.?(state.session_id, &context) == 0) {
        hideAll(engine);
        return;
    }
    defer _ = rime_api.*.free_context.?(&context);
    if (context.composition.length == 0) {
        hideAll(engine);
        return;
    }

    updatePreedit(engine, &context);
    updateLookupTable(engine, &context);
}

fn commitPendingText(engine: ?*c.IBusEngine, state: *EngineState) void {
    if (rime_api.*.get_commit == null or rime_api.*.free_commit == null) return;

    var commit: c.RimeCommit = undefined;
    rimeStructInit(c.RimeCommit, &commit);
    if (rime_api.*.get_commit.?(state.session_id, &commit) == 0) return;
    defer _ = rime_api.*.free_commit.?(&commit);

    if (commit.text != null and commit.text[0] != 0) {
        replaceStateText(&state.recent_commit_text, std.mem.span(commit.text));
        const text = c.ibus_text_new_from_string(commit.text);
        if (text != null) {
            c.ibus_engine_commit_text(engine, text);
        }
    }
}

fn updatePreedit(engine: ?*c.IBusEngine, context: *const c.RimeContext) void {
    const preedit = context.composition.preedit;
    if (preedit == null or preedit[0] == 0) {
        c.ibus_engine_hide_preedit_text(engine);
        return;
    }

    const text = c.ibus_text_new_from_string(preedit);
    if (text == null) return;

    const cursor_pos = utf8LenBefore(preedit, context.composition.cursor_pos);
    c.ibus_engine_update_preedit_text(engine, text, cursor_pos, gtrue);
}

fn updateLookupTable(
    engine: ?*c.IBusEngine,
    context: *const c.RimeContext,
) void {
    if (context.menu.num_candidates <= 0) {
        c.ibus_engine_hide_lookup_table(engine);
        return;
    }

    const table = c.ibus_lookup_table_new(@intCast(context.menu.page_size), 0, gtrue, gfalse);
    if (table == null) {
        c.ibus_engine_hide_lookup_table(engine);
        return;
    }
    c.ibus_lookup_table_set_orientation(table, c.IBUS_ORIENTATION_VERTICAL);

    const candidates = context.menu.candidates;
    const num_candidates: usize = @intCast(context.menu.num_candidates);
    for (0..num_candidates) |i| {
        const candidate = candidates[i];
        const text = makeCandidateText(candidate.text, candidate.comment);
        if (text != null) {
            c.ibus_lookup_table_append_candidate(table, text);
        }

        const label = makeCandidateLabel(&context.menu, i);
        if (label != null) {
            c.ibus_lookup_table_set_label(table, @intCast(i), label);
        }
    }

    c.ibus_lookup_table_set_cursor_pos(table, @intCast(context.menu.highlighted_candidate_index));
    c.ibus_engine_update_lookup_table(engine, table, gtrue);
}

fn makeCandidateText(text_ptr: [*c]u8, comment_ptr: [*c]u8) ?*c.IBusText {
    if (text_ptr == null) return null;
    if (comment_ptr == null or comment_ptr[0] == 0) {
        return c.ibus_text_new_from_string(text_ptr);
    }

    const allocator = std.heap.c_allocator;
    const joined = std.fmt.allocPrintSentinel(allocator, "{s} {s}", .{
        std.mem.span(text_ptr),
        std.mem.span(comment_ptr),
    }, 0) catch return c.ibus_text_new_from_string(text_ptr);
    defer allocator.free(joined);
    return c.ibus_text_new_from_string(joined.ptr);
}

fn makeCandidateLabel(menu: *const c.RimeMenu, index: usize) ?*c.IBusText {
    if (menu.select_keys != null) {
        const keys = std.mem.span(menu.select_keys);
        if (index < keys.len) {
            var buf: [2:0]u8 = .{ @intCast(keys[index]), 0 };
            return c.ibus_text_new_from_string(buf[0.. :0].ptr);
        }
    }

    var label_buf: [4]u8 = undefined;
    const digit = (index + 1) % 10;
    const label = std.fmt.bufPrintZ(&label_buf, "{d}", .{digit}) catch return null;
    return c.ibus_text_new_from_string(label.ptr);
}

fn utf8LenBefore(text: [*c]const u8, byte_len: c_int) c.guint {
    if (text == null or byte_len <= 0) return 0;
    const bounded = text[0..@intCast(byte_len)];
    return @intCast(std.unicode.utf8CountCodepoints(bounded) catch 0);
}

fn hideAll(engine: ?*c.IBusEngine) void {
    c.ibus_engine_hide_preedit_text(engine);
    c.ibus_engine_hide_auxiliary_text(engine);
    c.ibus_engine_hide_lookup_table(engine);
}

fn updateSurroundingText(state: *EngineState, text: []const u8, cursor_pos: c.guint) void {
    const cursor_byte = utf8ByteIndexForCursor(text, cursor_pos);
    var start = if (cursor_byte > max_context_bytes / 2) cursor_byte - max_context_bytes / 2 else 0;
    var end = @min(text.len, cursor_byte + max_context_bytes / 2);
    start = utf8BoundaryForward(text, start);
    end = utf8BoundaryBackward(text, end);
    if (start > end) {
        replaceStateText(&state.surrounding_text, null);
        return;
    }
    replaceStateText(&state.surrounding_text, text[start..end]);
}

fn replaceStateText(slot: *?[:0]u8, text: ?[]const u8) void {
    const allocator = std.heap.c_allocator;
    if (slot.*) |old| allocator.free(old);
    slot.* = null;

    const raw = text orelse return;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    const clipped = utf8SafeSuffix(trimmed, max_context_bytes);
    slot.* = allocator.dupeZ(u8, clipped) catch null;
}

fn buildVoiceHotwords(allocator: std.mem.Allocator, state: *const EngineState) !?[:0]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    defer list.deinit();

    if (state.surrounding_text) |text| try appendHotwordsFromText(&list, text);
    if (state.recent_commit_text) |text| try appendHotwordsFromText(&list, text);

    if (list.items.len == 0) return null;
    return try allocator.dupeZ(u8, list.items);
}

fn appendHotwordsFromText(list: *std.array_list.Managed(u8), text: []const u8) !void {
    var start: ?usize = null;
    var i: usize = 0;
    while (i < text.len and list.items.len < max_hotwords_bytes) {
        const step = utf8CodepointLen(text[i]);
        if (isHotwordSeparator(text[i])) {
            if (start) |s| try appendHotwordTerm(list, text[s..i]);
            start = null;
        } else if (start == null) {
            start = i;
        }
        i += @min(step, text.len - i);
    }
    if (start) |s| try appendHotwordTerm(list, text[s..@min(i, text.len)]);
}

fn appendHotwordTerm(list: *std.array_list.Managed(u8), raw: []const u8) !void {
    var term = std.mem.trim(u8, raw, " \t\r\n,.;:!?()[]{}<>\"'");
    if (term.len < 2 or list.items.len >= max_hotwords_bytes) return;
    const separator_len: usize = if (list.items.len == 0) 0 else 1;
    if (list.items.len + separator_len >= max_hotwords_bytes) return;
    const remaining = max_hotwords_bytes - list.items.len - separator_len;
    term = utf8SafePrefix(term, @min(max_hotword_term_bytes, remaining));
    if (term.len == 0) return;
    if (list.items.len != 0) try list.appendSlice("/");
    try list.appendSlice(term);
}

fn isHotwordSeparator(byte: u8) bool {
    return switch (byte) {
        0...' ', ',', '.', ';', ':', '!', '?', '(', ')', '[', ']', '{', '}', '<', '>', '"', '\'' => true,
        else => false,
    };
}

fn utf8ByteIndexForCursor(text: []const u8, cursor_pos: c.guint) usize {
    var byte_index: usize = 0;
    var cursor: c.guint = 0;
    while (byte_index < text.len and cursor < cursor_pos) : (cursor += 1) {
        byte_index += @min(utf8CodepointLen(text[byte_index]), text.len - byte_index);
    }
    return byte_index;
}

fn utf8SafeSuffix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    return text[utf8BoundaryForward(text, text.len - max_bytes)..];
}

fn utf8SafePrefix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    return text[0..utf8BoundaryBackward(text, max_bytes)];
}

fn utf8BoundaryForward(text: []const u8, index: usize) usize {
    var i = @min(index, text.len);
    while (i < text.len and (text[i] & 0xc0) == 0x80) : (i += 1) {}
    return i;
}

fn utf8BoundaryBackward(text: []const u8, index: usize) usize {
    var i = @min(index, text.len);
    while (i > 0 and i < text.len and (text[i] & 0xc0) == 0x80) : (i -= 1) {}
    return i;
}

fn utf8CodepointLen(first: u8) usize {
    if ((first & 0x80) == 0) return 1;
    if ((first & 0xe0) == 0xc0) return 2;
    if ((first & 0xf0) == 0xe0) return 3;
    if ((first & 0xf8) == 0xf0) return 4;
    return 1;
}

fn sendVoiceCommand(allocator: std.mem.Allocator, cmd: []const u8, request_id: u64) !VoiceReply {
    return sendVoiceCommandWithHotwords(allocator, cmd, request_id, null);
}

fn sendVoiceCommandWithHotwords(allocator: std.mem.Allocator, cmd: []const u8, request_id: u64, hotwords: ?[]const u8) !VoiceReply {
    const socket_path = try voiceSocketPath(allocator);
    defer allocator.free(socket_path);

    const fd = try connectVoiceSocket(socket_path);
    defer _ = c.close(fd);

    var request = std.array_list.Managed(u8).init(allocator);
    defer request.deinit();
    try request.appendSlice("{\"cmd\":");
    try appendJsonString(&request, cmd);
    try request.appendSlice(",\"request_id\":\"");
    try request.print("{d}", .{request_id});
    try request.appendSlice("\"");
    if (hotwords) |text| {
        if (text.len > 0) {
            try request.appendSlice(",\"hotwords\":");
            try appendJsonString(&request, text);
        }
    }
    try request.appendSlice("}\n");
    try writeAllFd(fd, request.items);

    const response = try readLineFd(allocator, fd, 64 * 1024);
    defer allocator.free(response);

    var parsed = try std.json.parseFromSlice(VoiceReplyJson, allocator, response, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();

    return .{
        .event = try allocator.dupe(u8, parsed.value.event),
        .text = if (parsed.value.text) |text| try allocator.dupe(u8, text) else null,
        .message = if (parsed.value.message) |message| try allocator.dupe(u8, message) else null,
    };
}

fn appendJsonString(list: *std.array_list.Managed(u8), value: []const u8) !void {
    try list.appendSlice("\"");
    for (value) |ch| {
        switch (ch) {
            '"' => try list.appendSlice("\\\""),
            '\\' => try list.appendSlice("\\\\"),
            '\n' => try list.appendSlice("\\n"),
            '\r' => try list.appendSlice("\\r"),
            '\t' => try list.appendSlice("\\t"),
            0...8, 11...12, 14...0x1f => try list.print("\\u{X:0>4}", .{ch}),
            else => try list.appendSlice(&.{ch}),
        }
    }
    try list.appendSlice("\"");
}

fn voiceSocketPath(allocator: std.mem.Allocator) ![:0]u8 {
    if (cstrEnv("ZIME_VOICE_SOCKET")) |path| return allocator.dupeZ(u8, path);
    if (cstrEnv("XDG_RUNTIME_DIR")) |runtime| {
        return std.fmt.allocPrintSentinel(allocator, "{s}/zime-voice.sock", .{runtime}, 0);
    }
    return std.fmt.allocPrintSentinel(allocator, "/tmp/zime-voice-{d}.sock", .{c.getuid()}, 0);
}

fn connectVoiceSocket(path: [:0]const u8) !c_int {
    if (path.len >= 108) return error.SocketPathTooLong;
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketCreateFailed;
    errdefer _ = c.close(fd);

    var addr: c.struct_sockaddr_un = undefined;
    @memset(std.mem.asBytes(&addr), 0);
    addr.sun_family = c.AF_UNIX;
    @memcpy(addr.sun_path[0..path.len], path);

    const len: c.socklen_t = @intCast(@offsetOf(c.struct_sockaddr_un, "sun_path") + path.len + 1);
    if (c.connect(fd, @ptrCast(&addr), len) != 0) return error.SocketConnectFailed;
    return fd;
}

fn writeAllFd(fd: c_int, bytes: []const u8) !void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const written = c.write(fd, bytes[pos..].ptr, bytes.len - pos);
        if (written < 0) return error.SocketWriteFailed;
        if (written == 0) return error.SocketWriteFailed;
        pos += @intCast(written);
    }
}

fn readLineFd(allocator: std.mem.Allocator, fd: c_int, max_len: usize) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();
    var buf: [512]u8 = undefined;

    while (list.items.len < max_len) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) return error.SocketReadFailed;
        if (n == 0) break;
        const chunk = buf[0..@intCast(n)];
        if (std.mem.indexOfScalar(u8, chunk, '\n')) |idx| {
            try list.appendSlice(chunk[0..idx]);
            break;
        }
        try list.appendSlice(chunk);
    }

    if (list.items.len == 0) return error.EmptySocketResponse;
    return list.toOwnedSlice();
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.log.err(fmt, args);
    std.process.exit(1);
}

test "UTF-8 safe prefix does not split multibyte codepoints" {
    try std.testing.expectEqualStrings("你", utf8SafePrefix("你好a", 4));
    try std.testing.expectEqualStrings("你好", utf8SafePrefix("你好a", 6));
    try std.testing.expectEqualStrings("abc", utf8SafePrefix("abc", 16));
}
