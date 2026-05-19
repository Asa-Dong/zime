const std = @import("std");

const c = @cImport({
    @cInclude("voice_ffi.h");
});

const default_model_type = "sense-voice";
const default_sense_voice_model_name = "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17";
const default_fire_red_ctc_model_name = "sherpa-onnx-fire-red-asr2-ctc-zh_en-int8-2026-02-25";
const default_fire_red_aed_model_name = "sherpa-onnx-fire-red-asr2-zh_en-int8-2026-02-26";
const default_funasr_nano_model_name = "sherpa-onnx-funasr-nano-int8-2025-12-30";
const default_qwen3_asr_model_name = "sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25";
const default_punct_model_name = "sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8";
const default_max_seconds: u32 = 60;
const default_language = "auto";
const min_audio_samples = 8000;
const silence_peak_threshold: f32 = 0.01;
const silence_mean_square_threshold: f64 = 0.00000225;
var recording_counter: u64 = 0;

const Request = struct {
    cmd: []const u8,
    request_id: ?[]const u8 = null,
    hotwords: ?[]const u8 = null,
};

const Service = struct {
    allocator: std.mem.Allocator,
    socket_path: [:0]u8,
    model_dir: [:0]u8,
    punct_model_dir: [:0]u8,
    model_type: [:0]u8,
    language: [:0]u8,
    use_hotwords: bool,
    enable_punct: bool,
    max_seconds: u32,
    recognizer: ?*const c.SherpaOnnxOfflineRecognizer = null,
    punctuator: ?*const c.SherpaOnnxOfflinePunctuation = null,
    recording_pid: c.pid_t = 0,
    recording_path: ?[:0]u8 = null,

    fn deinit(self: *Service) void {
        self.cancelRecording();
        if (self.recognizer) |recognizer| {
            c.SherpaOnnxDestroyOfflineRecognizer(recognizer);
            self.recognizer = null;
        }
        if (self.punctuator) |punctuator| {
            c.SherpaOnnxDestroyOfflinePunctuation(punctuator);
            self.punctuator = null;
        }
        if (self.recording_path) |path| self.allocator.free(path);
        self.allocator.free(self.socket_path);
        self.allocator.free(self.model_dir);
        self.allocator.free(self.punct_model_dir);
        self.allocator.free(self.model_type);
        self.allocator.free(self.language);
    }

    fn run(self: *Service) !void {
        const fd = try createServerSocket(self.socket_path);
        defer _ = c.close(fd);
        defer _ = c.unlink(self.socket_path.ptr);

        std.log.info("zime-voice listening on {s}", .{self.socket_path});

        while (true) {
            const client_fd = c.accept(fd, null, null);
            if (client_fd < 0) continue;
            self.handleClient(@intCast(client_fd)) catch |err| {
                std.log.warn("client handling failed: {s}", .{@errorName(err)});
            };
            _ = c.close(client_fd);
        }
    }

    fn handleClient(self: *Service, fd: c_int) !void {
        const line = try readLine(self.allocator, fd, 16 * 1024);
        defer self.allocator.free(line);

        var parsed = try std.json.parseFromSlice(Request, self.allocator, line, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        defer parsed.deinit();

        const request_id = parsed.value.request_id orelse "";
        const cmd = parsed.value.cmd;

        if (std.mem.eql(u8, cmd, "start")) {
            self.startRecording() catch |err| {
                try writeError(fd, request_id, err);
                return;
            };
            try writeEvent(fd, "started", request_id, .{});
        } else if (std.mem.eql(u8, cmd, "stop")) {
            const text = self.stopAndRecognize(parsed.value.hotwords orelse "") catch |err| {
                try writeError(fd, request_id, err);
                return;
            };
            defer self.allocator.free(text);
            try writeEvent(fd, "final", request_id, .{ .text = text });
        } else if (std.mem.eql(u8, cmd, "cancel")) {
            self.cancelRecording();
            try writeEvent(fd, "cancelled", request_id, .{});
        } else if (std.mem.eql(u8, cmd, "status")) {
            try writeEvent(fd, "status", request_id, .{
                .recording = self.recording_pid != 0,
                .model_loaded = self.recognizer != null,
            });
        } else {
            try writeEvent(fd, "error", request_id, .{ .message = "unknown command" });
        }
    }

    fn startRecording(self: *Service) !void {
        if (self.recording_pid != 0) return error.RecordingAlreadyActive;

        const path = try makeRecordingPath(self.allocator);
        errdefer self.allocator.free(path);
        const max_arg = try std.fmt.allocPrintSentinel(self.allocator, "{d}s", .{self.max_seconds}, 0);
        defer self.allocator.free(max_arg);

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            _ = c.zime_exec_pw_record(path.ptr, max_arg.ptr);
            c._exit(127);
        }

        self.recording_pid = pid;
        self.recording_path = path;
    }

    fn stopAndRecognize(self: *Service, hotwords: []const u8) ![]u8 {
        if (self.recording_pid == 0) return error.NoActiveRecording;

        const path = self.recording_path orelse return error.NoRecordingPath;
        const pid = self.recording_pid;
        self.recording_pid = 0;
        self.recording_path = null;
        defer self.allocator.free(path);
        defer _ = c.unlink(path.ptr);

        _ = c.kill(pid, c.SIGINT);
        var status: c_int = 0;
        _ = c.waitpid(pid, &status, 0);

        return self.recognizeFile(path, hotwords);
    }

    fn cancelRecording(self: *Service) void {
        if (self.recording_pid != 0) {
            _ = c.kill(self.recording_pid, c.SIGINT);
            var status: c_int = 0;
            _ = c.waitpid(self.recording_pid, &status, 0);
            self.recording_pid = 0;
        }
        if (self.recording_path) |path| {
            _ = c.unlink(path.ptr);
            self.allocator.free(path);
            self.recording_path = null;
        }
    }

    fn modelPath(self: *Service, relative: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(self.allocator, "{s}/{s}", .{ self.model_dir, relative }, 0);
    }

    fn requirePath(path: [:0]const u8, err: anyerror) !void {
        if (c.SherpaOnnxFileExists(path.ptr) == 0) return err;
    }

    fn makeFunASRNanoTokenizerPath(self: *Service) ![:0]u8 {
        const candidates = [_][]const u8{ "Qwen3-0.6B", "Qwen3-0.6 B" };
        for (candidates) |candidate| {
            const dir = try self.modelPath(candidate);
            const tokenizer_json = try std.fmt.allocPrintSentinel(self.allocator, "{s}/tokenizer.json", .{dir}, 0);
            defer self.allocator.free(tokenizer_json);

            if (c.SherpaOnnxFileExists(tokenizer_json.ptr) != 0) return dir;
            self.allocator.free(dir);
        }

        return error.TokenizerFileMissing;
    }

    fn makeQwen3AsrTokenizerPath(self: *Service) ![:0]u8 {
        const dir = try self.modelPath("tokenizer");
        errdefer self.allocator.free(dir);

        const vocab = try std.fmt.allocPrintSentinel(self.allocator, "{s}/vocab.json", .{dir}, 0);
        defer self.allocator.free(vocab);
        try requirePath(vocab, error.TokenizerFileMissing);

        const merges = try std.fmt.allocPrintSentinel(self.allocator, "{s}/merges.txt", .{dir}, 0);
        defer self.allocator.free(merges);
        try requirePath(merges, error.TokenizerFileMissing);

        return dir;
    }

    fn ensureRecognizer(self: *Service) !*const c.SherpaOnnxOfflineRecognizer {
        if (self.recognizer) |recognizer| return recognizer;

        var config: c.SherpaOnnxOfflineRecognizerConfig = std.mem.zeroes(c.SherpaOnnxOfflineRecognizerConfig);
        config.feat_config.sample_rate = 16000;
        config.feat_config.feature_dim = 80;
        config.model_config.num_threads = 2;
        config.model_config.provider = "cpu";
        config.decoding_method = "greedy_search";

        var tokens_path: ?[:0]u8 = null;
        defer if (tokens_path) |path| self.allocator.free(path);
        var model_path: ?[:0]u8 = null;
        defer if (model_path) |path| self.allocator.free(path);
        var encoder_path: ?[:0]u8 = null;
        defer if (encoder_path) |path| self.allocator.free(path);
        var decoder_path: ?[:0]u8 = null;
        defer if (decoder_path) |path| self.allocator.free(path);
        var encoder_adaptor_path: ?[:0]u8 = null;
        defer if (encoder_adaptor_path) |path| self.allocator.free(path);
        var llm_path: ?[:0]u8 = null;
        defer if (llm_path) |path| self.allocator.free(path);
        var embedding_path: ?[:0]u8 = null;
        defer if (embedding_path) |path| self.allocator.free(path);
        var tokenizer_path: ?[:0]u8 = null;
        defer if (tokenizer_path) |path| self.allocator.free(path);
        var conv_frontend_path: ?[:0]u8 = null;
        defer if (conv_frontend_path) |path| self.allocator.free(path);

        if (std.mem.eql(u8, self.model_type, "sense-voice")) {
            tokens_path = try self.modelPath("tokens.txt");
            try requirePath(tokens_path.?, error.TokensFileMissing);
            config.model_config.tokens = tokens_path.?.ptr;

            model_path = try self.modelPath("model.int8.onnx");
            const model = model_path.?;
            try requirePath(model, error.ModelFileMissing);
            config.model_config.sense_voice.model = model.ptr;
            config.model_config.sense_voice.language = self.language.ptr;
            config.model_config.sense_voice.use_itn = 1;
        } else if (std.mem.eql(u8, self.model_type, "fire-red-ctc")) {
            tokens_path = try self.modelPath("tokens.txt");
            try requirePath(tokens_path.?, error.TokensFileMissing);
            config.model_config.tokens = tokens_path.?.ptr;

            model_path = try self.modelPath("model.int8.onnx");
            const model = model_path.?;
            try requirePath(model, error.ModelFileMissing);
            config.model_config.modeling_unit = "cjkchar";
            config.model_config.fire_red_asr_ctc.model = model.ptr;
        } else if (std.mem.eql(u8, self.model_type, "fire-red-aed")) {
            tokens_path = try self.modelPath("tokens.txt");
            try requirePath(tokens_path.?, error.TokensFileMissing);
            config.model_config.tokens = tokens_path.?.ptr;

            encoder_path = try self.modelPath("encoder.int8.onnx");
            const encoder = encoder_path.?;
            decoder_path = try self.modelPath("decoder.int8.onnx");
            const decoder = decoder_path.?;
            try requirePath(encoder, error.EncoderFileMissing);
            try requirePath(decoder, error.DecoderFileMissing);
            config.model_config.modeling_unit = "cjkchar";
            config.model_config.fire_red_asr.encoder = encoder.ptr;
            config.model_config.fire_red_asr.decoder = decoder.ptr;
        } else if (std.mem.eql(u8, self.model_type, "funasr-nano")) {
            encoder_adaptor_path = try self.modelPath("encoder_adaptor.int8.onnx");
            const encoder_adaptor = encoder_adaptor_path.?;
            llm_path = try self.modelPath("llm.int8.onnx");
            const llm = llm_path.?;
            embedding_path = try self.modelPath("embedding.int8.onnx");
            const embedding = embedding_path.?;
            tokenizer_path = try self.makeFunASRNanoTokenizerPath();
            const tokenizer = tokenizer_path.?;

            try requirePath(encoder_adaptor, error.EncoderAdaptorFileMissing);
            try requirePath(llm, error.LlmFileMissing);
            try requirePath(embedding, error.EmbeddingFileMissing);

            config.model_config.funasr_nano.encoder_adaptor = encoder_adaptor.ptr;
            config.model_config.funasr_nano.llm = llm.ptr;
            config.model_config.funasr_nano.embedding = embedding.ptr;
            config.model_config.funasr_nano.tokenizer = tokenizer.ptr;
            config.model_config.funasr_nano.system_prompt = "You are a helpful assistant.";
            config.model_config.funasr_nano.user_prompt = "语音转写：";
            config.model_config.funasr_nano.max_new_tokens = 512;
            config.model_config.funasr_nano.temperature = 0.000001;
            config.model_config.funasr_nano.top_p = 0.8;
            config.model_config.funasr_nano.seed = 42;
            if (!std.mem.eql(u8, self.language, "auto")) config.model_config.funasr_nano.language = self.language.ptr;
            config.model_config.funasr_nano.itn = 1;
        } else if (std.mem.eql(u8, self.model_type, "qwen3-asr")) {
            conv_frontend_path = try self.modelPath("conv_frontend.onnx");
            const conv_frontend = conv_frontend_path.?;
            encoder_path = try self.modelPath("encoder.int8.onnx");
            const encoder = encoder_path.?;
            decoder_path = try self.modelPath("decoder.int8.onnx");
            const decoder = decoder_path.?;
            tokenizer_path = try self.makeQwen3AsrTokenizerPath();
            const tokenizer = tokenizer_path.?;

            try requirePath(conv_frontend, error.ConvFrontendFileMissing);
            try requirePath(encoder, error.EncoderFileMissing);
            try requirePath(decoder, error.DecoderFileMissing);

            config.model_config.qwen3_asr.conv_frontend = conv_frontend.ptr;
            config.model_config.qwen3_asr.encoder = encoder.ptr;
            config.model_config.qwen3_asr.decoder = decoder.ptr;
            config.model_config.qwen3_asr.tokenizer = tokenizer.ptr;
            config.model_config.qwen3_asr.max_total_len = 512;
            config.model_config.qwen3_asr.max_new_tokens = 512;
            config.model_config.qwen3_asr.temperature = 0.000001;
            config.model_config.qwen3_asr.top_p = 0.8;
            config.model_config.qwen3_asr.seed = 42;
        } else {
            return error.UnsupportedModelType;
        }

        const recognizer = c.SherpaOnnxCreateOfflineRecognizer(&config) orelse return error.CreateRecognizerFailed;
        self.recognizer = recognizer;
        return recognizer;
    }

    fn recognizeFile(self: *Service, path: [:0]const u8, hotwords: []const u8) ![]u8 {
        const wave = c.SherpaOnnxReadWave(path.ptr) orelse return error.ReadWaveFailed;
        defer c.SherpaOnnxFreeWave(wave);

        if (shouldSkipAudio(wave)) {
            return self.allocator.dupe(u8, "");
        }

        const recognizer = try self.ensureRecognizer();
        var hotwords_z: ?[:0]u8 = null;
        defer if (hotwords_z) |text| self.allocator.free(text);
        if (self.use_hotwords and hotwords.len > 0) hotwords_z = try self.allocator.dupeZ(u8, hotwords);
        const maybe_stream = if (hotwords_z) |text|
            c.SherpaOnnxCreateOfflineStreamWithHotwords(recognizer, text.ptr)
        else
            c.SherpaOnnxCreateOfflineStream(recognizer);
        const stream = maybe_stream orelse return error.CreateStreamFailed;
        defer c.SherpaOnnxDestroyOfflineStream(stream);

        c.SherpaOnnxAcceptWaveformOffline(stream, wave.*.sample_rate, wave.*.samples, wave.*.num_samples);
        c.SherpaOnnxDecodeOfflineStream(recognizer, stream);

        const result = c.SherpaOnnxGetOfflineStreamResult(stream) orelse return error.DecodeFailed;
        defer c.SherpaOnnxDestroyOfflineRecognizerResult(result);

        const raw = if (result.*.text == null) "" else std.mem.span(result.*.text);
        const cleaned = try cleanSenseVoiceText(self.allocator, raw);
        defer self.allocator.free(cleaned);
        return self.applyPunctuation(cleaned);
    }

    fn ensurePunctuator(self: *Service) !*const c.SherpaOnnxOfflinePunctuation {
        if (self.punctuator) |punctuator| return punctuator;

        var model_path: ?[:0]u8 = try std.fmt.allocPrintSentinel(self.allocator, "{s}/model.int8.onnx", .{self.punct_model_dir}, 0);
        defer if (model_path) |path| self.allocator.free(path);
        if (c.SherpaOnnxFileExists(model_path.?.ptr) == 0) {
            self.allocator.free(model_path.?);
            model_path = null;
            model_path = try std.fmt.allocPrintSentinel(self.allocator, "{s}/model.onnx", .{self.punct_model_dir}, 0);
            if (c.SherpaOnnxFileExists(model_path.?.ptr) == 0) return error.PunctuationModelFileMissing;
        }

        var config: c.SherpaOnnxOfflinePunctuationConfig = std.mem.zeroes(c.SherpaOnnxOfflinePunctuationConfig);
        config.model.ct_transformer = model_path.?.ptr;
        config.model.num_threads = 1;
        config.model.provider = "cpu";

        const punctuator = c.SherpaOnnxCreateOfflinePunctuation(&config) orelse return error.CreatePunctuationFailed;
        self.punctuator = punctuator;
        return punctuator;
    }

    fn applyPunctuation(self: *Service, text: []const u8) ![]u8 {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (!self.enable_punct or trimmed.len == 0) return self.allocator.dupe(u8, trimmed);

        const punctuator = try self.ensurePunctuator();
        const input = try self.allocator.dupeZ(u8, trimmed);
        defer self.allocator.free(input);

        const output = c.SherpaOfflinePunctuationAddPunct(punctuator, input.ptr) orelse return error.PunctuationFailed;
        defer c.SherpaOfflinePunctuationFreeText(output);
        const punctuated = std.mem.trim(u8, std.mem.span(output), " \t\r\n");
        return self.allocator.dupe(u8, punctuated);
    }

    fn selfTest(self: *Service) ![]u8 {
        const candidates = [_][]const u8{
            "test_wavs/zh.wav",
            "test_wavs/0.wav",
            "test_wavs/en.wav",
            "test_wavs/dia_hunan.wav",
            "test_wavs/codeswitch.wav",
            "test_wavs/cantonese.wav",
            "test_wavs/ja1.wav",
            "test_wavs/qiqiu1.wav",
        };

        for (candidates) |candidate| {
            const path = try self.modelPath(candidate);
            if (c.SherpaOnnxFileExists(path.ptr) != 0) {
                defer self.allocator.free(path);
                return try self.recognizeFile(path, "");
            }
            self.allocator.free(path);
        }

        return error.SelfTestWaveMissing;
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.c_allocator;

    var args = std.process.Args.Iterator.init(init.args);
    _ = args.skip();
    if (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--self-test")) {
            var service = try makeService(allocator);
            defer service.deinit();
            const text = try service.selfTest();
            defer allocator.free(text);
            if (text.len == 0) return error.EmptySelfTestResult;
            std.debug.print("{s}\n", .{text});
            return;
        }
    }

    var service = try makeService(allocator);
    defer service.deinit();
    try service.run();
}

fn makeService(allocator: std.mem.Allocator) !Service {
    const socket_path = try makeSocketPath(allocator);
    errdefer allocator.free(socket_path);
    const model_type = try makeModelType(allocator);
    errdefer allocator.free(model_type);
    const model_dir = try makeModelDir(allocator, model_type);
    errdefer allocator.free(model_dir);
    const punct_model_dir = try makePunctModelDir(allocator);
    errdefer allocator.free(punct_model_dir);
    const language = try makeLanguage(allocator);
    errdefer allocator.free(language);
    const use_hotwords = parseEnvBool("ZIME_VOICE_USE_HOTWORDS") orelse false;
    const enable_punct = parseEnvBool("ZIME_VOICE_ENABLE_PUNCT") orelse shouldPunctuateByDefault(model_type);
    const max_seconds = parseEnvU32("ZIME_VOICE_MAX_SECONDS") orelse default_max_seconds;
    return .{
        .allocator = allocator,
        .socket_path = socket_path,
        .model_dir = model_dir,
        .punct_model_dir = punct_model_dir,
        .model_type = model_type,
        .language = language,
        .use_hotwords = use_hotwords,
        .enable_punct = enable_punct,
        .max_seconds = max_seconds,
    };
}

fn makeSocketPath(allocator: std.mem.Allocator) ![:0]u8 {
    if (cstrEnv("ZIME_VOICE_SOCKET")) |path| return allocator.dupeZ(u8, path);
    if (cstrEnv("XDG_RUNTIME_DIR")) |runtime| {
        return std.fmt.allocPrintSentinel(allocator, "{s}/zime-voice.sock", .{runtime}, 0);
    }
    return std.fmt.allocPrintSentinel(allocator, "/tmp/zime-voice-{d}.sock", .{c.getuid()}, 0);
}

fn makeModelDir(allocator: std.mem.Allocator, model_type: []const u8) ![:0]u8 {
    if (cstrEnv("ZIME_VOICE_MODEL_DIR")) |dir| return allocator.dupeZ(u8, dir);
    return makeDefaultModelDir(allocator, try defaultModelName(model_type));
}

fn makePunctModelDir(allocator: std.mem.Allocator) ![:0]u8 {
    if (cstrEnv("ZIME_VOICE_PUNCT_MODEL_DIR")) |dir| return allocator.dupeZ(u8, dir);
    return makeDefaultModelDir(allocator, default_punct_model_name);
}

fn makeDefaultModelDir(allocator: std.mem.Allocator, model_name: []const u8) ![:0]u8 {
    const base = cstrEnv("XDG_DATA_HOME") orelse blk: {
        const home = cstrEnv("HOME") orelse ".";
        break :blk try std.fmt.allocPrintSentinel(allocator, "{s}/.local/share", .{home}, 0);
    };
    return std.fmt.allocPrintSentinel(allocator, "{s}/zime/voice/models/{s}", .{ base, model_name }, 0);
}

fn makeModelType(allocator: std.mem.Allocator) ![:0]u8 {
    const raw = cstrEnv("ZIME_VOICE_MODEL_TYPE") orelse default_model_type;
    return allocator.dupeZ(u8, canonicalModelType(raw) orelse raw);
}

fn canonicalModelType(model_type: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, model_type, "sensevoice") or std.mem.eql(u8, model_type, "sense-voice")) return "sense-voice";
    if (std.mem.eql(u8, model_type, "firered") or std.mem.eql(u8, model_type, "fire-red") or
        std.mem.eql(u8, model_type, "firered-ctc") or std.mem.eql(u8, model_type, "fire-red-ctc"))
    {
        return "fire-red-ctc";
    }
    if (std.mem.eql(u8, model_type, "firered-aed") or std.mem.eql(u8, model_type, "fire-red-aed")) return "fire-red-aed";
    if (std.mem.eql(u8, model_type, "funasr") or std.mem.eql(u8, model_type, "fun-asr") or
        std.mem.eql(u8, model_type, "funasr-nano") or std.mem.eql(u8, model_type, "fun-asr-nano"))
    {
        return "funasr-nano";
    }
    if (std.mem.eql(u8, model_type, "qwen3") or std.mem.eql(u8, model_type, "qwen3-asr") or
        std.mem.eql(u8, model_type, "qwen-asr"))
    {
        return "qwen3-asr";
    }
    return null;
}

fn defaultModelName(model_type: []const u8) ![]const u8 {
    if (std.mem.eql(u8, model_type, "sense-voice")) return default_sense_voice_model_name;
    if (std.mem.eql(u8, model_type, "fire-red-ctc")) return default_fire_red_ctc_model_name;
    if (std.mem.eql(u8, model_type, "fire-red-aed")) return default_fire_red_aed_model_name;
    if (std.mem.eql(u8, model_type, "funasr-nano")) return default_funasr_nano_model_name;
    if (std.mem.eql(u8, model_type, "qwen3-asr")) return default_qwen3_asr_model_name;
    return error.UnsupportedModelType;
}

fn shouldPunctuateByDefault(model_type: []const u8) bool {
    return !std.mem.eql(u8, model_type, "sense-voice") and !std.mem.eql(u8, model_type, "funasr-nano") and !std.mem.eql(u8, model_type, "qwen3-asr");
}

fn makeLanguage(allocator: std.mem.Allocator) ![:0]u8 {
    const language = cstrEnv("ZIME_VOICE_LANGUAGE") orelse default_language;
    return allocator.dupeZ(u8, language);
}

fn makeRecordingPath(allocator: std.mem.Allocator) ![:0]u8 {
    const runtime = cstrEnv("XDG_RUNTIME_DIR") orelse "/tmp";
    recording_counter += 1;
    return std.fmt.allocPrintSentinel(allocator, "{s}/zime-voice-{d}-{d}-{d}.wav", .{
        runtime,
        c.getpid(),
        c.time(null),
        recording_counter,
    }, 0);
}

fn createServerSocket(path: [:0]const u8) !c_int {
    if (path.len >= 108) return error.SocketPathTooLong;

    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketCreateFailed;
    errdefer _ = c.close(fd);

    _ = c.unlink(path.ptr);

    var addr: c.struct_sockaddr_un = undefined;
    @memset(std.mem.asBytes(&addr), 0);
    addr.sun_family = c.AF_UNIX;
    @memcpy(addr.sun_path[0..path.len], path);

    const len: c.socklen_t = @intCast(@offsetOf(c.struct_sockaddr_un, "sun_path") + path.len + 1);
    if (c.bind(fd, @ptrCast(&addr), len) != 0) return error.SocketBindFailed;
    if (c.chmod(path.ptr, 0o600) != 0) return error.SocketChmodFailed;
    if (c.listen(fd, 4) != 0) return error.SocketListenFailed;
    return fd;
}

fn readLine(allocator: std.mem.Allocator, fd: c_int, max_len: usize) ![]u8 {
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

    return list.toOwnedSlice();
}

const EventOptions = struct {
    text: ?[]const u8 = null,
    message: ?[]const u8 = null,
    recording: ?bool = null,
    model_loaded: ?bool = null,
};

fn writeEvent(fd: c_int, event: []const u8, request_id: []const u8, options: EventOptions) !void {
    var list = std.array_list.Managed(u8).init(std.heap.c_allocator);
    defer list.deinit();

    try list.appendSlice("{\"event\":");
    try appendJsonString(&list, event);
    try list.appendSlice(",\"request_id\":");
    try appendJsonString(&list, request_id);
    if (options.text) |text| {
        try list.appendSlice(",\"text\":");
        try appendJsonString(&list, text);
    }
    if (options.message) |message| {
        try list.appendSlice(",\"message\":");
        try appendJsonString(&list, message);
    }
    if (options.recording) |recording| {
        try list.print(",\"recording\":{}", .{recording});
    }
    if (options.model_loaded) |model_loaded| {
        try list.print(",\"model_loaded\":{}", .{model_loaded});
    }
    try list.appendSlice("}\n");
    try writeAll(fd, list.items);
}

fn writeError(fd: c_int, request_id: []const u8, err: anyerror) !void {
    try writeEvent(fd, "error", request_id, .{ .message = errorMessage(err) });
}

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.RecordingAlreadyActive => "recording already active",
        error.NoActiveRecording => "no active recording",
        error.NoRecordingPath => "recording path missing",
        error.ForkFailed => "failed to start recorder",
        error.ModelFileMissing => "model.int8.onnx missing",
        error.EncoderFileMissing => "encoder.int8.onnx missing",
        error.DecoderFileMissing => "decoder.int8.onnx missing",
        error.ConvFrontendFileMissing => "conv_frontend.onnx missing",
        error.EncoderAdaptorFileMissing => "encoder_adaptor.int8.onnx missing",
        error.LlmFileMissing => "llm.int8.onnx missing",
        error.EmbeddingFileMissing => "embedding.int8.onnx missing",
        error.TokenizerFileMissing => "Qwen3 tokenizer missing",
        error.TokensFileMissing => "tokens.txt missing",
        error.PunctuationModelFileMissing => "punctuation model missing",
        error.UnsupportedModelType => "unsupported model type",
        error.CreateRecognizerFailed => "failed to load recognizer",
        error.CreatePunctuationFailed => "failed to load punctuation model",
        error.ReadWaveFailed => "failed to read recorded wav",
        error.CreateStreamFailed => "failed to create recognizer stream",
        error.DecodeFailed => "recognition failed",
        error.PunctuationFailed => "punctuation failed",
        else => @errorName(err),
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

fn writeAll(fd: c_int, bytes: []const u8) !void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const n = c.write(fd, bytes[pos..].ptr, bytes.len - pos);
        if (n < 0) return error.SocketWriteFailed;
        if (n == 0) return error.SocketWriteFailed;
        pos += @intCast(n);
    }
}

fn cleanSenseVoiceText(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    defer list.deinit();

    var i: usize = 0;
    while (i < raw.len) {
        if (i + 2 <= raw.len and raw[i] == '<' and raw[i + 1] == '|') {
            if (std.mem.indexOf(u8, raw[i + 2 ..], "|>")) |end| {
                i += 2 + end + 2;
                continue;
            }
        }
        try list.append(raw[i]);
        i += 1;
    }

    const trimmed = std.mem.trim(u8, list.items, " \t\r\n");
    return allocator.dupe(u8, trimmed);
}

fn shouldSkipAudio(wave: *const c.SherpaOnnxWave) bool {
    if (wave.*.num_samples <= 0 or wave.*.samples == null) return true;
    const n: usize = @intCast(wave.*.num_samples);
    if (n < min_audio_samples) return true;

    const samples = wave.*.samples[0..n];
    var peak: f32 = 0;
    var sum_square: f64 = 0;
    for (samples) |sample| {
        const abs_sample = if (sample < 0) -sample else sample;
        if (abs_sample > peak) peak = abs_sample;
        sum_square += @as(f64, @floatCast(sample)) * @as(f64, @floatCast(sample));
    }

    return peak < silence_peak_threshold and (sum_square / @as(f64, @floatFromInt(n))) < silence_mean_square_threshold;
}

fn cstrEnv(name: [*:0]const u8) ?[]const u8 {
    const value = c.getenv(name);
    if (value == null or value[0] == 0) return null;
    return std.mem.span(value);
}

fn parseEnvU32(name: [*:0]const u8) ?u32 {
    const value = cstrEnv(name) orelse return null;
    return std.fmt.parseUnsigned(u32, value, 10) catch null;
}

fn parseEnvBool(name: [*:0]const u8) ?bool {
    const value = cstrEnv(name) orelse return null;
    if (std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true") or std.ascii.eqlIgnoreCase(value, "yes")) {
        return true;
    }
    if (std.mem.eql(u8, value, "0") or std.ascii.eqlIgnoreCase(value, "false") or std.ascii.eqlIgnoreCase(value, "no")) {
        return false;
    }
    return null;
}

test "clean SenseVoice tags" {
    const cleaned = try cleanSenseVoiceText(std.testing.allocator, "<|zh|><|NEUTRAL|>你好。");
    defer std.testing.allocator.free(cleaned);
    try std.testing.expectEqualStrings("你好。", cleaned);
}

test "parse voice request JSON" {
    var parsed = try std.json.parseFromSlice(Request, std.testing.allocator, "{\"cmd\":\"stop\",\"request_id\":\"unit\",\"hotwords\":\"Zime/雾凇拼音\"}", .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("stop", parsed.value.cmd);
    try std.testing.expectEqualStrings("unit", parsed.value.request_id.?);
    try std.testing.expectEqualStrings("Zime/雾凇拼音", parsed.value.hotwords.?);
}

test "canonical voice model type aliases" {
    try std.testing.expectEqualStrings("sense-voice", canonicalModelType("sensevoice").?);
    try std.testing.expectEqualStrings("fire-red-ctc", canonicalModelType("firered").?);
    try std.testing.expectEqualStrings("fire-red-aed", canonicalModelType("firered-aed").?);
    try std.testing.expectEqualStrings("funasr-nano", canonicalModelType("fun-asr-nano").?);
    try std.testing.expectEqualStrings("qwen3-asr", canonicalModelType("qwen3").?);
    try std.testing.expect(canonicalModelType("unknown-model") == null);
}

test "default model name follows model type" {
    try std.testing.expectEqualStrings(default_sense_voice_model_name, try defaultModelName("sense-voice"));
    try std.testing.expectEqualStrings(default_fire_red_ctc_model_name, try defaultModelName("fire-red-ctc"));
    try std.testing.expectEqualStrings(default_fire_red_aed_model_name, try defaultModelName("fire-red-aed"));
    try std.testing.expectEqualStrings(default_funasr_nano_model_name, try defaultModelName("funasr-nano"));
    try std.testing.expectEqualStrings(default_qwen3_asr_model_name, try defaultModelName("qwen3-asr"));
    try std.testing.expectError(error.UnsupportedModelType, defaultModelName("unknown-model"));
}

test "punctuation defaults skip already-punctuated SenseVoice" {
    try std.testing.expect(!shouldPunctuateByDefault("sense-voice"));
    try std.testing.expect(shouldPunctuateByDefault("fire-red-ctc"));
    try std.testing.expect(shouldPunctuateByDefault("fire-red-aed"));
    try std.testing.expect(!shouldPunctuateByDefault("funasr-nano"));
    try std.testing.expect(!shouldPunctuateByDefault("qwen3-asr"));
}
