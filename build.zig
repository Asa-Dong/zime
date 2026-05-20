const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const voice_enabled = b.option(bool, "voice", "Build the optional local voice input service") orelse false;
    const portable_rpath = b.option(bool, "portable-rpath", "Use bundle-relative rpath for the optional voice service") orelse false;

    const exe = b.addExecutable(.{
        .name = "zime-ibus",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    configureIbusModule(b, exe.root_module);

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the IBus engine in the foreground");
    run_step.dependOn(&run_cmd.step);

    const ibus_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_ibus_tests = b.addRunArtifact(ibus_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_ibus_tests.step);

    if (voice_enabled) {
        const sherpa_root = b.graph.environ_map.get("SHERPA_ONNX_ROOT") orelse {
            std.debug.print("error: -Dvoice=true requires SHERPA_ONNX_ROOT to point at a sherpa-onnx shared-lib install\n", .{});
            std.process.exit(1);
        };
        const sherpa_include = b.pathJoin(&.{ sherpa_root, "include" });
        const sherpa_lib = b.pathJoin(&.{ sherpa_root, "lib" });

        const voice_exe = b.addExecutable(.{
            .name = "zime-voice",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/voice_service.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });

        configureVoiceModule(b, voice_exe.root_module, sherpa_include, sherpa_lib, portable_rpath);
        if (portable_rpath) {
            voice_exe.each_lib_rpath = false;
        }

        b.installArtifact(voice_exe);

        const voice_tests = b.addTest(.{
            .root_module = voice_exe.root_module,
        });
        const run_voice_tests = b.addRunArtifact(voice_tests);
        test_step.dependOn(&run_voice_tests.step);
    }
}

fn configureIbusModule(b: *std.Build, module: *std.Build.Module) void {
    module.addIncludePath(b.path("src"));
    module.linkSystemLibrary("c", .{});
    module.linkSystemLibrary("ibus-1.0", .{ .use_pkg_config = .force });
    module.linkSystemLibrary("glib-2.0", .{ .use_pkg_config = .force });
    module.linkSystemLibrary("gobject-2.0", .{ .use_pkg_config = .force });
    module.linkSystemLibrary("gio-2.0", .{ .use_pkg_config = .force });
    module.linkSystemLibrary("rime", .{ .use_pkg_config = .force });
    module.linkSystemLibrary("dl", .{});
}

fn configureVoiceModule(
    b: *std.Build,
    module: *std.Build.Module,
    sherpa_include: []const u8,
    sherpa_lib: []const u8,
    portable_rpath: bool,
) void {
    module.addIncludePath(b.path("src"));
    module.addIncludePath(.{ .cwd_relative = sherpa_include });
    module.addLibraryPath(.{ .cwd_relative = sherpa_lib });
    if (portable_rpath) {
        module.addRPathSpecial("$ORIGIN/../lib/sherpa-onnx/lib");
    } else {
        module.addRPath(.{ .cwd_relative = sherpa_lib });
    }
    module.linkSystemLibrary("c", .{});
    module.linkSystemLibrary("sherpa-onnx-c-api", .{});
}
