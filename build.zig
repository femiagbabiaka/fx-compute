const std = @import("std");

const WasmSurface = enum {
    none,
    core,
    term,
};

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const keep_symbols = b.option(bool, "keep-symbols", "Keep debug symbols in wasm binary") orelse false;

    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });

    const wasm_options = b.addOptions();
    wasm_options.addOption([]const u8, "git_commit", "compute-spike");
    wasm_options.addOption([]const u8, "app_version", "0.1.0");
    wasm_options.addOption([]const u8, "update_channel", "stable");
    wasm_options.addOption(WasmSurface, "wasm_surface", .core);
    wasm_options.addOption(bool, "libfx", true);
    wasm_options.addOption(bool, "trace_log", false);
    wasm_options.addOption(bool, "builtin_tools", false);
    wasm_options.addOption(bool, "libfx_kernel", true);
    wasm_options.addOption([]const u8, "google_oauth_client_secret", "");

    const cold_blobs_wf = b.addWriteFiles();
    const cold_blobs_src = cold_blobs_wf.add("cold_blobs.zig",
        \\pub const Span = struct {
        \\    offset: u32,
        \\    len: u32,
        \\};
        \\
    );
    const cold_blobs_mod = b.createModule(.{
        .root_source_file = cold_blobs_src,
    });

    const fx_mod = b.createModule(.{
        .root_source_file = b.path("fx_bridge.zig"),
        .target = wasm_target,
        .optimize = optimize,
        .single_threaded = true,
        .link_libc = true,
        .stack_check = false,
        .stack_protector = false,
        .omit_frame_pointer = true,
        .unwind_tables = .none,
        .error_tracing = false,
        .strip = !keep_symbols,
    });
    fx_mod.addImport("build_options", wasm_options.createModule());
    fx_mod.addImport("cold_blobs", cold_blobs_mod);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = wasm_target,
        .optimize = optimize,
        .single_threaded = true,
        .link_libc = true,
        .stack_check = false,
        .stack_protector = false,
        .omit_frame_pointer = true,
        .unwind_tables = .none,
        .error_tracing = false,
        .strip = !keep_symbols,
    });
    exe_mod.addImport("fx", fx_mod);
    exe_mod.addImport("build_options", wasm_options.createModule());

    const exe = b.addExecutable(.{
        .name = "fx-compute",
        .root_module = exe_mod,
    });
    exe.stack_size = 1024 * 1024;

    b.installArtifact(exe);
}
