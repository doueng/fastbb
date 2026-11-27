const std = @import("std");

// fastbb's runtime: one executable, build/fbb (bench/runtimes.edn).
// zig build -p build --release  installs it as build/fbb, in ReleaseSafe,
// which keeps assertions on; without --release it is a Debug build, 7x slower.
//
// Regex is PCRE2 with its JIT (docs/design.html), compiled from source into
// the binary so fbb stays one static file. -Dpcre2=DIR names the unpacked
// pcre2 source; the default is where `guix build --source pcre2` was
// unpacked for development, ~/.cache/fastbb/src/pcre2-10.47.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .abi = .musl, .cpu_model = .native } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const home = b.graph.env_map.get("HOME") orelse "/";
    const pcre2_dir = b.option([]const u8, "pcre2", "unpacked pcre2 source directory") orelse
        b.pathJoin(&.{ home, ".cache/fastbb/src/pcre2-10.47" });

    const mod = b.createModule(.{
        .root_source_file = b.path("runtime/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        // The canary check costs every call of the evaluator about 5%; the
        // runtime's own bounds checks (ReleaseSafe) stay on.
        .stack_protector = false,
        // -Dstrip drops debug info before the image is appended; a strip
        // afterwards would cut the image off (guix.scm).
        .strip = b.option(bool, "strip", "strip debug info (default false)"),
    });
    addPcre2(b, mod, pcre2_dir);
    const exe = b.addExecutable(.{ .name = "fbb", .root_module = mod, .linkage = .static });
    // build/fbb is the runtime with its core image appended (runtime/image.zig):
    // the raw binary boots from core.clj and saves the image, which then
    // goes on the end of a copy, padded so it starts on a 64K boundary.
    // -Dimage=false installs the raw binary.
    if (b.option(bool, "image", "append the core image (default true)") orelse true) {
        const dump = b.addRunArtifact(exe);
        dump.addArg("--dump-image");
        const img = dump.addOutputFileArg("fbb.img");
        const join = b.addSystemCommand(&.{ "sh", "-c", "cp \"$1\" \"$3\" && chmod u+w \"$3\" && truncate -s %65536 \"$3\" && cat \"$2\" >> \"$3\"", "_" });
        join.addArtifactArg(exe);
        join.addFileArg(img);
        const out = join.addOutputFileArg("fbb");
        const install = b.addInstallFileWithDir(out, .prefix, "fbb");
        b.getInstallStep().dependOn(&install.step);
    } else {
        const install = b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .prefix } });
        b.getInstallStep().dependOn(&install.step);
    }

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "structure invariants of the runtime").dependOn(&run_tests.step);
}

const pcre2_sources = [_][]const u8{
    "pcre2_auto_possess.c", "pcre2_chkdint.c",      "pcre2_compile.c",     "pcre2_compile_cgroup.c",
    "pcre2_compile_class.c", "pcre2_config.c",       "pcre2_context.c",     "pcre2_extuni.c",
    "pcre2_find_bracket.c",  "pcre2_jit_compile.c",  "pcre2_maketables.c",  "pcre2_match.c",
    "pcre2_match_data.c",    "pcre2_match_next.c",   "pcre2_newline.c",     "pcre2_ord2utf.c",
    "pcre2_pattern_info.c",  "pcre2_script_run.c",   "pcre2_string_utils.c", "pcre2_study.c",
    "pcre2_substring.c",     "pcre2_tables.c",       "pcre2_ucd.c",         "pcre2_valid_utf.c",
    "pcre2_xclass.c",        "pcre2_error.c",
};

fn addPcre2(b: *std.Build, mod: *std.Build.Module, dir: []const u8) void {
    const src = b.pathJoin(&.{ dir, "src" });
    // The generic config and header, and the default character tables, as
    // the pcre2 build would generate them.
    const gen = b.addWriteFiles();
    _ = gen.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ src, "config.h.generic" }) }, "config.h");
    _ = gen.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ src, "pcre2.h.generic" }) }, "pcre2.h");
    const tables = gen.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ src, "pcre2_chartables.c.dist" }) }, "pcre2_chartables.c");
    mod.addIncludePath(gen.getDirectory());
    mod.addIncludePath(.{ .cwd_relative = src });
    const flags = [_][]const u8{
        "-DHAVE_CONFIG_H",        "-DPCRE2_CODE_UNIT_WIDTH=8", "-DSUPPORT_UNICODE",
        "-DSUPPORT_JIT",          "-DPCRE2_STATIC",            "-DHAVE_MEMMOVE",
        "-fno-sanitize=undefined",
    };
    mod.addCSourceFiles(.{ .root = .{ .cwd_relative = src }, .files = &pcre2_sources, .flags = &flags });
    mod.addCSourceFile(.{ .file = tables, .flags = &flags });
}
