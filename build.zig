//! zig build              Build zig-out/bin/{zhdl-parse, gramc}
//! zig build test         Run all unit tests and integration tests
//! zig build run -- <grammar.gram> <input.sv>
//! zig build corpus       Run the regression corpus (tests/corpus/manifest.txt) and print per-file results (including interpreter/generator diffs)
//! zig build bench -Doptimize=ReleaseFast   Speed comparison: interpreter vs the generated parser
//! zig build emit-ir      Write the generated grammar IR to zig-out/gen/sv_subset_ir.zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Frontend library: all the logic lives here; the CLI is only a thin layer
    const zhdl = b.addModule("zhdl", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "zhdl-parse",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zhdl", .module = zhdl }},
        }),
    });
    b.installArtifact(exe);

    const gramc = b.addExecutable(.{
        .name = "gramc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gramc_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zhdl", .module = zhdl }},
        }),
    });
    b.installArtifact(gramc);

    // ── Generated parser ──
    // Step 1: at build time, run gramc to compile the .gram into a "pure data" Zig source file (stored in the build cache).
    // Step 2: the sv_parser module reads that data at comptime, and engine.Generated() emits specialized parse functions for it.
    // Change the .gram and the next zig build regenerates it automatically. To inspect the generated IR: zig build emit-ir (written to zig-out/gen/).
    const emit_ir = b.addRunArtifact(gramc);
    emit_ir.addFileArg(b.path("grammars/sv_subset.gram"));
    emit_ir.addArg("--emit-zig");
    const sv_ir_zig = emit_ir.addOutputFileArg("sv_subset_ir.zig");
    const sv_ir_mod = b.createModule(.{
        .root_source_file = sv_ir_zig,
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zhdl", .module = zhdl }},
    });
    const sv_parser = b.addModule("sv_parser", .{
        .root_source_file = b.path("src/sv_parser.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zhdl", .module = zhdl },
            .{ .name = "sv_subset_ir", .module = sv_ir_mod },
        },
    });
    const install_ir = b.addInstallFile(sv_ir_zig, "gen/sv_subset_ir.zig");
    b.step("emit-ir", "Write the generated grammar IR to zig-out/gen/sv_subset_ir.zig").dependOn(&install_ir.step);

    // Corpus regression: zig build corpus (also part of zig build test)
    // Each task is run once with the interpreter and once with the generated parser, and the results are compared byte for byte (differential testing).
    const corpus = b.addExecutable(.{
        .name = "zhdl-corpus",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/corpus_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zhdl", .module = zhdl },
                .{ .name = "sv_parser", .module = sv_parser },
            },
        }),
    });
    b.installArtifact(corpus);
    exe.root_module.addImport("sv_parser", sv_parser);
    const corpus_run = b.addRunArtifact(corpus);
    corpus_run.addFileArg(b.path("grammars/sv_subset.gram"));
    corpus_run.addDirectoryArg(b.path("tests/corpus"));
    corpus_run.addPassthruArgs();
    b.step("corpus", "Run the regression corpus (tests/corpus/manifest.txt)").dependOn(&corpus_run.step);

    // Benchmark: zig build bench -Doptimize=ReleaseFast (interpreter vs generated parser, whole corpus)
    const bench_run = b.addRunArtifact(corpus);
    bench_run.addFileArg(b.path("grammars/sv_subset.gram"));
    bench_run.addDirectoryArg(b.path("tests/corpus"));
    bench_run.addArgs(&.{ "--bench", "20" });
    bench_run.addPassthruArgs();
    bench_run.has_side_effects = true;
    b.step("bench", "Benchmark interpreter vs generated parser on the corpus (use -Doptimize=ReleaseFast)").dependOn(&bench_run.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run zhdl-parse").dependOn(&run_cmd.step);

    // Unit tests (test blocks under src/)
    const unit = b.addTest(.{ .root_module = zhdl });

    // Integration tests (tests/): the grammar and .sv files are embedded via @embedFile
    const it_mod = b.createModule(.{
        .root_source_file = b.path("tests/frontend_tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zhdl", .module = zhdl }},
    });
    it_mod.addAnonymousImport("sv_subset.gram", .{ .root_source_file = b.path("grammars/sv_subset.gram") });
    it_mod.addAnonymousImport("ibex_pkg.sv", .{ .root_source_file = b.path("tests/corpus/ibex/rtl/ibex_pkg.sv") });
    it_mod.addAnonymousImport("ibex_alu.sv", .{ .root_source_file = b.path("tests/corpus/ibex/rtl/ibex_alu.sv") });
    it_mod.addAnonymousImport("ibex_counter.sv", .{ .root_source_file = b.path("tests/corpus/ibex/rtl/ibex_counter.sv") });
    it_mod.addImport("sv_parser", sv_parser);
    const integ = b.addTest(.{ .root_module = it_mod });

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&b.addRunArtifact(unit).step);
    test_step.dependOn(&b.addRunArtifact(integ).step);
    const corpus_quiet = b.addRunArtifact(corpus);
    corpus_quiet.addFileArg(b.path("grammars/sv_subset.gram"));
    corpus_quiet.addDirectoryArg(b.path("tests/corpus"));
    corpus_quiet.addArg("-q");
    test_step.dependOn(&corpus_quiet.step);
}
