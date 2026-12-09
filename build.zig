//! zig build              构建 zig-out/bin/{zhdl-parse, gramc}
//! zig build test         运行全部单元测试与集成测试
//! zig build run -- <grammar.gram> <input.sv>
//! zig build corpus       跑回归语料（tests/corpus/manifest.txt），打印逐文件结果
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

    // 语料回归：zig build corpus（也是 zig build test 的一部分）
    const corpus = b.addExecutable(.{
        .name = "zhdl-corpus",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/corpus_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zhdl", .module = zhdl }},
        }),
    });
    b.installArtifact(corpus);
    const corpus_run = b.addRunArtifact(corpus);
    corpus_run.addFileArg(b.path("grammars/sv_subset.gram"));
    corpus_run.addDirectoryArg(b.path("tests/corpus"));
    corpus_run.addPassthruArgs();
    b.step("corpus", "Run the regression corpus (tests/corpus/manifest.txt)").dependOn(&corpus_run.step);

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
