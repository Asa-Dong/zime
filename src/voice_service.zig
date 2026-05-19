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
const default_correction_timeout_ms: u32 = 8000;
const default_correction_max_bytes: usize = 4096;
const default_correction_ollama_host = "http://127.0.0.1:11434";
const default_correction_ollama_model = "qwen3:4b-instruct-2507-q4_K_M";
const default_correction_ollama_keep_alive = "30m";
const default_correction_ollama_num_predict: u32 = 64;
const default_correction_prompt_template =
    "任务：把中文语音识别结果修成用户更可能说出的原句。规则：可以修正高置信的同音/近音错字、" ++
    "不合上下文的合法词、地名/常见短语的近音错词、ASR常见错词、明显漏字和明显英文技术词拼写错误；" ++
    "没有较明确错误就原样输出；必须保留原句所有信息、词序、句子数量和问号；" ++
    "不要删词；不要润色；不要补充新内容；只输出最终句子。\n" ++
    "例子：这个输入法的语音识别有时候会漏子。=>这个输入法的语音识别有时候会漏字。\n" ++
    "例子：然后同步一下项目近度。=>然后同步一下项目进度。\n" ++
    "例子：能不能帮我看一下这个soket报错。=>能不能帮我看一下这个socket报错。\n" ++
    "例子：这个模型识别有一点飘，尤其是短剧。=>这个模型识别有一点飘，尤其是短句。\n" ++
    "例子：我来自那个东杯呀。=>我来自那个东北呀。\n" ++
    "原句：{input}\n结果：";
const max_correction_prompt_template_bytes: usize = 16 * 1024;
const max_ollama_response_bytes: usize = 1024 * 1024;
const min_audio_samples = 8000;
const silence_peak_threshold: f32 = 0.01;
const silence_mean_square_threshold: f64 = 0.00000225;
var recording_counter: u64 = 0;

const Request = struct {
    cmd: []const u8,
    request_id: ?[]const u8 = null,
    hotwords: ?[]const u8 = null,
};

const SpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(self: *SpinLock) void {
        while (self.locked.swap(true, .acquire)) {
            while (self.locked.load(.monotonic)) {
                std.Thread.yield() catch {};
            }
        }
    }

    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

const Service = struct {
    allocator: std.mem.Allocator,
    state_mutex: SpinLock = .{},
    recognition_mutex: SpinLock = .{},
    socket_path: [:0]u8,
    model_dir: [:0]u8,
    punct_model_dir: [:0]u8,
    model_type: [:0]u8,
    language: [:0]u8,
    correction_ollama_host: [:0]u8,
    correction_ollama_model: [:0]u8,
    correction_ollama_keep_alive: [:0]u8,
    correction_ollama_num_predict: u32,
    correction_prompt_template: []u8,
    use_hotwords: bool,
    enable_punct: bool,
    enable_correction: bool,
    correction_debug: bool,
    correction_timeout_ms: u32,
    max_seconds: u32,
    recognizer: ?*const c.SherpaOnnxOfflineRecognizer = null,
    punctuator: ?*const c.SherpaOnnxOfflinePunctuation = null,
    model_loaded: std.atomic.Value(bool) = .init(false),
    recording_pid: c.pid_t = 0,
    recording_path: ?[:0]u8 = null,

    fn deinit(self: *Service) void {
        self.cancelRecording();
        if (self.recognizer) |recognizer| {
            c.SherpaOnnxDestroyOfflineRecognizer(recognizer);
            self.recognizer = null;
            self.model_loaded.store(false, .release);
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
        self.allocator.free(self.correction_ollama_host);
        self.allocator.free(self.correction_ollama_model);
        self.allocator.free(self.correction_ollama_keep_alive);
        self.allocator.free(self.correction_prompt_template);
    }

    fn run(self: *Service) !void {
        const fd = try createServerSocket(self.socket_path);
        defer _ = c.close(fd);
        defer _ = c.unlink(self.socket_path.ptr);

        std.log.info("zime-voice listening on {s}", .{self.socket_path});

        while (true) {
            const client_fd = c.accept(fd, null, null);
            if (client_fd < 0) continue;
            const owned_fd: c_int = @intCast(client_fd);
            const thread = std.Thread.spawn(.{}, handleClientThread, .{ self, owned_fd }) catch |err| {
                std.log.warn("failed to spawn client handler: {s}", .{@errorName(err)});
                self.handleClient(owned_fd) catch |handle_err| {
                    std.log.warn("client handling failed: {s}", .{@errorName(handle_err)});
                };
                _ = c.close(owned_fd);
                continue;
            };
            thread.detach();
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
                .recording = self.isRecording(),
                .model_loaded = self.model_loaded.load(.acquire),
            });
        } else {
            try writeEvent(fd, "error", request_id, .{ .message = "unknown command" });
        }
    }

    fn startRecording(self: *Service) !void {
        const path = try makeRecordingPath(self.allocator);
        errdefer self.allocator.free(path);
        const max_arg = try std.fmt.allocPrintSentinel(self.allocator, "{d}s", .{self.max_seconds}, 0);
        defer self.allocator.free(max_arg);

        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        if (self.recording_pid != 0) return error.RecordingAlreadyActive;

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
        self.state_mutex.lock();
        if (self.recording_pid == 0) {
            self.state_mutex.unlock();
            return error.NoActiveRecording;
        }

        const path = self.recording_path orelse {
            self.state_mutex.unlock();
            return error.NoRecordingPath;
        };
        const pid = self.recording_pid;
        self.recording_pid = 0;
        self.recording_path = null;

        _ = c.kill(pid, c.SIGINT);
        var status: c_int = 0;
        _ = c.waitpid(pid, &status, 0);
        self.state_mutex.unlock();

        defer self.allocator.free(path);
        defer _ = c.unlink(path.ptr);

        self.recognition_mutex.lock();
        defer self.recognition_mutex.unlock();
        return self.recognizeFile(path, hotwords);
    }

    fn cancelRecording(self: *Service) void {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();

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

    fn isRecording(self: *Service) bool {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        return self.recording_pid != 0;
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
        self.model_loaded.store(true, .release);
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
        const punctuated = try self.applyPunctuation(cleaned);
        defer self.allocator.free(punctuated);
        return self.applyCorrection(punctuated);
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

    fn applyCorrection(self: *Service, text: []const u8) ![]u8 {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (!self.enable_correction or trimmed.len == 0) return self.allocator.dupe(u8, trimmed);

        const raw_output = runOllamaCorrection(
            self.allocator,
            self.correction_ollama_host,
            self.correction_ollama_model,
            self.correction_ollama_keep_alive,
            self.correction_ollama_num_predict,
            self.correction_prompt_template,
            trimmed,
            self.correction_timeout_ms,
        ) catch |err| {
            std.log.warn("voice correction skipped: {s}", .{@errorName(err)});
            if (self.correction_debug) {
                std.log.info("voice correction failed: input=\"{s}\" error=\"{s}\"", .{ trimmed, @errorName(err) });
            }
            return self.allocator.dupe(u8, trimmed);
        };
        defer self.allocator.free(raw_output);

        const accepted = acceptedCorrectionOutput(trimmed, raw_output) orelse {
            if (self.correction_debug) {
                std.log.info("voice correction rejected: input=\"{s}\" raw_len={d}", .{ trimmed, raw_output.len });
            }
            return self.allocator.dupe(u8, trimmed);
        };
        if (self.correction_debug) {
            std.log.info("voice correction: input=\"{s}\" output=\"{s}\"", .{ trimmed, accepted });
        }
        return self.allocator.dupe(u8, accepted);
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

fn handleClientThread(service: *Service, fd: c_int) void {
    defer _ = c.close(fd);
    service.handleClient(fd) catch |err| {
        std.log.warn("client handling failed: {s}", .{@errorName(err)});
    };
}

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
    const correction_ollama_host = try makeEnvZ(allocator, "ZIME_VOICE_CORRECTION_OLLAMA_HOST", cstrEnv("OLLAMA_HOST") orelse default_correction_ollama_host);
    errdefer allocator.free(correction_ollama_host);
    const correction_ollama_model = try makeEnvZ(allocator, "ZIME_VOICE_CORRECTION_OLLAMA_MODEL", default_correction_ollama_model);
    errdefer allocator.free(correction_ollama_model);
    const correction_ollama_keep_alive = try makeEnvZ(allocator, "ZIME_VOICE_CORRECTION_OLLAMA_KEEPALIVE", default_correction_ollama_keep_alive);
    errdefer allocator.free(correction_ollama_keep_alive);
    const correction_prompt_template = try makeCorrectionPromptTemplate(allocator);
    errdefer allocator.free(correction_prompt_template);
    const use_hotwords = parseEnvBool("ZIME_VOICE_USE_HOTWORDS") orelse false;
    const enable_punct = parseEnvBool("ZIME_VOICE_ENABLE_PUNCT") orelse shouldPunctuateByDefault(model_type);
    const enable_correction = parseEnvBool("ZIME_VOICE_ENABLE_CORRECTION") orelse false;
    const correction_debug = parseEnvBool("ZIME_VOICE_CORRECTION_DEBUG") orelse false;
    const correction_timeout_ms = parseEnvU32("ZIME_VOICE_CORRECTION_TIMEOUT_MS") orelse default_correction_timeout_ms;
    const correction_ollama_num_predict = parseEnvU32("ZIME_VOICE_CORRECTION_OLLAMA_NUM_PREDICT") orelse default_correction_ollama_num_predict;
    const max_seconds = parseEnvU32("ZIME_VOICE_MAX_SECONDS") orelse default_max_seconds;
    return .{
        .allocator = allocator,
        .socket_path = socket_path,
        .model_dir = model_dir,
        .punct_model_dir = punct_model_dir,
        .model_type = model_type,
        .language = language,
        .correction_ollama_host = correction_ollama_host,
        .correction_ollama_model = correction_ollama_model,
        .correction_ollama_keep_alive = correction_ollama_keep_alive,
        .correction_ollama_num_predict = correction_ollama_num_predict,
        .correction_prompt_template = correction_prompt_template,
        .use_hotwords = use_hotwords,
        .enable_punct = enable_punct,
        .enable_correction = enable_correction,
        .correction_debug = correction_debug,
        .correction_timeout_ms = correction_timeout_ms,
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

fn runOllamaCorrection(
    allocator: std.mem.Allocator,
    raw_host: []const u8,
    model: []const u8,
    keep_alive: []const u8,
    num_predict: u32,
    prompt_template: []const u8,
    input: []const u8,
    timeout_ms: u32,
) ![]u8 {
    const parsed_host = try parseOllamaHost(raw_host);
    const prompt = try makeCorrectionPrompt(allocator, prompt_template, input);
    defer allocator.free(prompt);
    const payload = try makeOllamaPayload(allocator, model, keep_alive, num_predict, prompt);
    defer allocator.free(payload);

    const response = try postOllamaGenerate(allocator, parsed_host, payload, timeout_ms);
    defer allocator.free(response);

    const body = try makeHttpBody(allocator, response);
    defer allocator.free(body);
    const text = try parseOllamaResponseText(allocator, body);
    defer allocator.free(text);
    return try cleanOllamaCorrectionResponse(allocator, text, input);
}

const OllamaHost = struct {
    host: []const u8,
    port: u16,
};

fn parseOllamaHost(raw: []const u8) !OllamaHost {
    var rest = raw;
    if (std.mem.startsWith(u8, rest, "http://")) {
        rest = rest["http://".len..];
    } else if (std.mem.startsWith(u8, rest, "https://")) {
        return error.UnsupportedOllamaScheme;
    }

    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        rest = rest[0..slash];
    }
    if (rest.len == 0) return error.InvalidOllamaHost;

    var host = rest;
    var port: u16 = 11434;
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon| {
        host = rest[0..colon];
        port = std.fmt.parseUnsigned(u16, rest[colon + 1 ..], 10) catch return error.InvalidOllamaHost;
    }
    if (host.len == 0) return error.InvalidOllamaHost;
    return .{ .host = host, .port = port };
}

fn makeCorrectionPrompt(allocator: std.mem.Allocator, prompt_template: []const u8, input: []const u8) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();

    const placeholder = "{input}";
    var rest = prompt_template;
    var replaced = false;
    while (std.mem.indexOf(u8, rest, placeholder)) |idx| {
        replaced = true;
        try list.appendSlice(rest[0..idx]);
        try list.appendSlice(input);
        rest = rest[idx + placeholder.len ..];
    }
    try list.appendSlice(rest);

    if (!replaced) {
        if (prompt_template.len > 0 and !isAsciiWhitespace(prompt_template[prompt_template.len - 1])) {
            try list.appendSlice("\n");
        }
        try list.appendSlice("原句：");
        try list.appendSlice(input);
        try list.appendSlice("\n结果：");
    }

    return list.toOwnedSlice();
}

fn isAsciiWhitespace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

fn makeCorrectionPromptTemplate(allocator: std.mem.Allocator) ![]u8 {
    const raw = cstrEnv("ZIME_VOICE_CORRECTION_PROMPT") orelse default_correction_prompt_template;
    if (raw.len > max_correction_prompt_template_bytes) return error.CorrectionPromptTooLarge;
    return try expandPromptEscapes(allocator, raw);
}

fn expandPromptEscapes(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();

    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            switch (raw[i + 1]) {
                'n' => {
                    try list.append('\n');
                    i += 2;
                    continue;
                },
                'r' => {
                    try list.append('\r');
                    i += 2;
                    continue;
                },
                't' => {
                    try list.append('\t');
                    i += 2;
                    continue;
                },
                '\\' => {
                    try list.append('\\');
                    i += 2;
                    continue;
                },
                '"' => {
                    try list.append('"');
                    i += 2;
                    continue;
                },
                else => {},
            }
        }
        try list.append(raw[i]);
        i += 1;
    }

    return list.toOwnedSlice();
}

fn makeOllamaPayload(
    allocator: std.mem.Allocator,
    model: []const u8,
    keep_alive: []const u8,
    num_predict: u32,
    prompt: []const u8,
) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();
    try list.appendSlice("{\"model\":");
    try appendJsonString(&list, model);
    try list.appendSlice(",\"prompt\":");
    try appendJsonString(&list, prompt);
    try list.appendSlice(",\"stream\":false,\"keep_alive\":");
    try appendJsonString(&list, keep_alive);
    try list.print(
        ",\"options\":{{\"temperature\":0,\"top_p\":0.1,\"num_predict\":{d},\"repeat_penalty\":1.4,\"stop\":[",
        .{num_predict},
    );
    try appendJsonString(&list, "\n");
    try list.appendSlice(",");
    try appendJsonString(&list, "<|im_end|>");
    try list.appendSlice("]}}}");
    return list.toOwnedSlice();
}

fn postOllamaGenerate(allocator: std.mem.Allocator, host: OllamaHost, payload: []const u8, timeout_ms: u32) ![]u8 {
    const fd = try connectOllama(host, timeout_ms);
    defer _ = c.close(fd);

    var request = std.array_list.Managed(u8).init(allocator);
    defer request.deinit();
    try request.appendSlice("POST /api/generate HTTP/1.1\r\nHost: ");
    try request.appendSlice(host.host);
    try request.print(":{d}\r\nContent-Type: application/json\r\nAccept: application/json\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n", .{ host.port, payload.len });
    try request.appendSlice(payload);
    try writeAll(fd, request.items);
    return try readHttpResponse(allocator, fd, max_ollama_response_bytes);
}

fn connectOllama(host: OllamaHost, timeout_ms: u32) !c_int {
    const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (fd < 0) return error.OllamaConnectFailed;
    errdefer _ = c.close(fd);

    var timeout = c.struct_timeval{
        .tv_sec = @intCast(@max(@as(u32, 1), (timeout_ms + 999) / 1000)),
        .tv_usec = 0,
    };
    _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_RCVTIMEO, @ptrCast(&timeout), @sizeOf(c.struct_timeval));
    _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_SNDTIMEO, @ptrCast(&timeout), @sizeOf(c.struct_timeval));

    var addr: c.struct_sockaddr_in = undefined;
    @memset(std.mem.asBytes(&addr), 0);
    addr.sin_family = c.AF_INET;
    addr.sin_port = c.htons(host.port);

    const ipv4 = if (std.mem.eql(u8, host.host, "localhost")) "127.0.0.1" else host.host;
    const ipv4_z = try std.heap.c_allocator.dupeZ(u8, ipv4);
    defer std.heap.c_allocator.free(ipv4_z);
    if (c.inet_pton(c.AF_INET, ipv4_z.ptr, &addr.sin_addr) != 1) return error.UnsupportedOllamaHost;

    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_in)) != 0) return error.OllamaConnectFailed;
    return fd;
}

fn readHttpResponse(allocator: std.mem.Allocator, fd: c_int, max_len: usize) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();
    var buf: [4096]u8 = undefined;

    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) return error.OllamaReadFailed;
        if (n == 0) break;
        const chunk = buf[0..@intCast(n)];
        if (list.items.len + chunk.len > max_len) return error.OllamaResponseTooLarge;
        try list.appendSlice(chunk);
    }
    return list.toOwnedSlice();
}

fn makeHttpBody(allocator: std.mem.Allocator, response: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, response, "HTTP/1.1 200") and !std.mem.startsWith(u8, response, "HTTP/1.0 200")) {
        return error.OllamaHttpFailed;
    }
    const header_end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.InvalidOllamaResponse;
    const headers = response[0..header_end];
    const body = response[header_end + 4 ..];
    if (std.ascii.indexOfIgnoreCase(headers, "transfer-encoding: chunked") != null) {
        return try decodeChunkedBody(allocator, body);
    }
    return allocator.dupe(u8, body);
}

fn decodeChunkedBody(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var list = std.array_list.Managed(u8).init(allocator);
    errdefer list.deinit();
    var rest = body;
    while (true) {
        const line_end = std.mem.indexOf(u8, rest, "\r\n") orelse return error.InvalidOllamaResponse;
        const size_text = rest[0..line_end];
        const size = std.fmt.parseUnsigned(usize, size_text, 16) catch return error.InvalidOllamaResponse;
        rest = rest[line_end + 2 ..];
        if (size == 0) break;
        if (rest.len < size + 2) return error.InvalidOllamaResponse;
        try list.appendSlice(rest[0..size]);
        rest = rest[size + 2 ..];
    }
    return list.toOwnedSlice();
}

const OllamaGenerateResponse = struct {
    response: []const u8 = "",
};

fn parseOllamaResponseText(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var parsed = try std.json.parseFromSlice(OllamaGenerateResponse, allocator, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    return allocator.dupe(u8, parsed.value.response);
}

fn cleanOllamaCorrectionResponse(allocator: std.mem.Allocator, raw: []const u8, input: []const u8) ![]u8 {
    var normalized = std.array_list.Managed(u8).init(allocator);
    defer normalized.deinit();
    for (raw) |ch| {
        if (ch != '\r') try normalized.append(ch);
    }
    var text = std.mem.trim(u8, normalized.items, " \t\r\n");
    if (std.mem.indexOfScalar(u8, text, '\n') != null) {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len > 0) {
                text = trimmed;
                break;
            }
        }
    }

    const prefixes = [_][]const u8{
        "输出：",
        "输出:",
        "纠正结果：",
        "纠正结果:",
        "纠正后的句子：",
        "纠正后的句子:",
        "正确句子：",
        "正确句子:",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) {
            text = std.mem.trim(u8, text[prefix.len..], " \t\r\n");
            break;
        }
    }

    const markers = [_][]const u8{ "结果：", "结果:", "输出：", "输出:", "纠正后：", "纠正后:" };
    for (markers) |marker| {
        if (std.mem.indexOf(u8, text, marker)) |idx| {
            text = std.mem.trim(u8, text[idx + marker.len ..], " \t\r\n");
        }
    }
    const arrows = [_][]const u8{ "=>", "=＞" };
    for (arrows) |arrow| {
        if (std.mem.lastIndexOf(u8, text, arrow)) |idx| {
            text = std.mem.trim(u8, text[idx + arrow.len ..], " \t\r\n");
        }
    }

    if (text.len >= 2 and text[0] == text[text.len - 1] and isQuote(text[0])) {
        text = std.mem.trim(u8, text[1 .. text.len - 1], " \t\r\n");
    }

    const source_boundaries = sentenceBoundaryCount(input);
    if (source_boundaries > 0) {
        var seen: usize = 0;
        var end: usize = text.len;
        var i: usize = 0;
        while (i < text.len) {
            const len = sentenceBoundaryAt(text[i..]);
            if (len > 0) {
                seen += 1;
                if (seen >= source_boundaries) {
                    end = i + len;
                    break;
                }
                i += len;
            } else {
                i += 1;
            }
        }
        text = std.mem.trim(u8, text[0..end], " \t\r\n");
    }

    return allocator.dupe(u8, text);
}

fn isQuote(ch: u8) bool {
    return ch == '"' or ch == '\'';
}

fn sentenceBoundaryAt(text: []const u8) usize {
    const boundaries = [_][]const u8{ "。", "？", "！", ".", "?", "!" };
    for (boundaries) |boundary| {
        if (std.mem.startsWith(u8, text, boundary)) return boundary.len;
    }
    return 0;
}

fn acceptedCorrectionOutput(input: []const u8, raw_output: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw_output, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed.len > default_correction_max_bytes) return null;
    if (std.mem.indexOfScalar(u8, trimmed, 0) != null) return null;
    if (std.mem.indexOfScalar(u8, trimmed, '\n') != null) return null;
    if (std.mem.indexOfScalar(u8, trimmed, '\r') != null) return null;

    const input_sentence_count = sentenceBoundaryCount(input);
    if (input_sentence_count > 1 and sentenceBoundaryCount(trimmed) < input_sentence_count) return null;
    if (questionMarkCount(trimmed) < questionMarkCount(input)) return null;
    if (input.len >= 24 and trimmed.len * 4 < input.len * 3) return null;

    const max_reasonable_len = if (input.len > (std.math.maxInt(usize) - 128) / 3)
        std.math.maxInt(usize)
    else
        input.len * 3 + 128;
    if (trimmed.len > max_reasonable_len) return null;

    return trimmed;
}

fn sentenceBoundaryCount(text: []const u8) usize {
    return countOccurrences(text, "。") +
        countOccurrences(text, "？") +
        countOccurrences(text, "！") +
        countOccurrences(text, ".") +
        countOccurrences(text, "?") +
        countOccurrences(text, "!");
}

fn questionMarkCount(text: []const u8) usize {
    return countOccurrences(text, "？") + countOccurrences(text, "?");
}

fn countOccurrences(text: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return 0;
    var count: usize = 0;
    var rest = text;
    while (std.mem.indexOf(u8, rest, needle)) |idx| {
        count += 1;
        rest = rest[idx + needle.len ..];
    }
    return count;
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

fn makeEnvZ(allocator: std.mem.Allocator, name: [*:0]const u8, default_value: []const u8) ![:0]u8 {
    return try allocator.dupeZ(u8, cstrEnv(name) orelse default_value);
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

test "voice correction output guard accepts simple rewrite" {
    const accepted = acceptedCorrectionOutput("我要用zime输入", "我要用 Zime 输入\n").?;
    try std.testing.expectEqualStrings("我要用 Zime 输入", accepted);
}

test "voice correction output guard rejects noisy output" {
    try std.testing.expect(acceptedCorrectionOutput("你好", "\n") == null);
    try std.testing.expect(acceptedCorrectionOutput("你好", "第一行\n第二行") == null);
    try std.testing.expect(acceptedCorrectionOutput("你好", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx") == null);
    try std.testing.expect(acceptedCorrectionOutput("你来自哪里？我来自那个东北呀。", "我来自那个东北呀。") == null);
    try std.testing.expect(acceptedCorrectionOutput("今天我们九点半开个短会，然后同步一下项目进度。", "同步一下项目进度。") == null);
}

test "correction prompt template replaces input and decodes escapes" {
    const decoded = try expandPromptEscapes(std.testing.allocator, "规则\\n原句：{input}\\n结果：");
    defer std.testing.allocator.free(decoded);
    const prompt = try makeCorrectionPrompt(std.testing.allocator, decoded, "这个soket报错");
    defer std.testing.allocator.free(prompt);
    try std.testing.expectEqualStrings("规则\n原句：这个soket报错\n结果：", prompt);

    const prefix_prompt = try makeCorrectionPrompt(std.testing.allocator, "只修错别字。", "漏子");
    defer std.testing.allocator.free(prefix_prompt);
    try std.testing.expectEqualStrings("只修错别字。\n原句：漏子\n结果：", prefix_prompt);
}

test "parse Ollama correction host" {
    const parsed = try parseOllamaHost("http://127.0.0.1:11434");
    try std.testing.expectEqualStrings("127.0.0.1", parsed.host);
    try std.testing.expectEqual(@as(u16, 11434), parsed.port);

    const local = try parseOllamaHost("localhost:12345/api/generate");
    try std.testing.expectEqualStrings("localhost", local.host);
    try std.testing.expectEqual(@as(u16, 12345), local.port);
}

test "clean Ollama correction response preserves source sentence count" {
    const cleaned = try cleanOllamaCorrectionResponse(
        std.testing.allocator,
        "纠正结果：第一句没问题。第二句同步一下项目进度。多余解释。",
        "第一句没问题。第二句同步一下项目近度。",
    );
    defer std.testing.allocator.free(cleaned);
    try std.testing.expectEqualStrings("第一句没问题。第二句同步一下项目进度。", cleaned);
}
