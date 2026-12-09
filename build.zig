//! zig build              构建 zig-out/bin/{zhdl-parse, gramc}
//! zig build test         运行全部单元测试与集成测试
//! zig build run -- <grammar.gram> <input.sv>
//! zig build corpus       跑回归语料（tests/corpus/manifest.txt），打印逐文件结果（含解释器/生成器差分）
//! zig build bench -Doptimize=ReleaseFast   解释器 vs 生成的解析器的速度对比
//! zig build emit-ir      把生成的文法 IR 写到 zig-out/gen/sv_subset_ir.zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 前端库：所有逻辑都在这里，CLI 只是薄薄一层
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

    // ── 生成的解析器 ──
    // 第 1 步：构建时运行 gramc，把 .gram 编译成"纯数据"的 Zig 源文件（放在构建缓存里）。
    // 第 2 步：sv_parser 模块在 comptime 读这份数据，engine.Generated() 为它生成专门的解析函数。
    // 改了 .gram，下一次 zig build 会自动重新生成。想看生成的 IR：zig build emit-ir（输出到 zig-out/gen/）。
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

    // 语料回归：zig build corpus（也是 zig build test 的一部分）
    // 每个任务都同时用解释器和生成的解析器跑一遍，并逐字节比较结果（差分测试）。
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

    // 基准：zig build bench -Doptimize=ReleaseFast（解释器 vs 生成的解析器，整个语料）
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

    // 单元测试（src/ 内的 test 块）
    const unit = b.addTest(.{ .root_module = zhdl });

    // 集成测试（tests/）：文法与 .sv 文件通过 @embedFile 嵌入
    const it_mod = b.createModule(.{
        .root_source_file = b.path("tests/frontend_tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zhdl", .module = zhdl }},
    });
    it_mod.addAnonymousImport("sv_subset.gram", .{ .root_source_file = b.path("grammars/sv_subset.gram") });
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
