const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const voice_enabled = b.option(bool, "voice", "Build the optional local voice input service") orelse false;

    const exe = b.addExecutable(.{
        .name = "zime-ibus",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    exe.root_module.addIncludePath(b.path("src"));
    exe.root_module.linkSystemLibrary("c", .{});
    exe.root_module.linkSystemLibrary("ibus-1.0", .{ .use_pkg_config = .force });
    exe.root_module.linkSystemLibrary("glib-2.0", .{ .use_pkg_config = .force });
    exe.root_module.linkSystemLibrary("gobject-2.0", .{ .use_pkg_config = .force });
    exe.root_module.linkSystemLibrary("gio-2.0", .{ .use_pkg_config = .force });
    exe.root_module.linkSystemLibrary("rime", .{ .use_pkg_config = .force });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the IBus engine in the foreground");
    run_step.dependOn(&run_cmd.step);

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

        voice_exe.root_module.addIncludePath(b.path("src"));
        voice_exe.root_module.addIncludePath(.{ .cwd_relative = sherpa_include });
        voice_exe.root_module.addLibraryPath(.{ .cwd_relative = sherpa_lib });
        voice_exe.root_module.addRPath(.{ .cwd_relative = sherpa_lib });
        voice_exe.root_module.linkSystemLibrary("c", .{});
        voice_exe.root_module.linkSystemLibrary("sherpa-onnx-c-api", .{});

        b.installArtifact(voice_exe);
    }
}
