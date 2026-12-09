# zig-hdl / design — 设计文件夹

完整的设计文档是一个 Page（链接见聊天）。本目录放设计期的草图；**可运行的代码在 `../src/`，文法在 `../grammars/`。**

| 文件 | 内容 |
|---|---|
| `grammar_ir.zig` | v0.1 的 IR 草图（字符串池 + 类型化下标）。实现版见 `src/ir.zig` |
| `cst.zig` | v0.1 的 CST 布局草图 + 无损往返测试。实现版见 `src/cst.zig` |
| `host_hooks.zig` | v0.1 的钩子接口草图。实现版见 `src/hooks.zig`、`src/sv_hooks.zig` |
| `interp_sketch.zig` | v0.1 的最小解释器骨架。实现版见 `src/engine.zig` |

`sv_subset.gram` 已移到 `../grammars/sv_subset.gram`（唯一的正式版本）。

## 已定决策（2026-12-09）
1. 独立词法器（DFA），不做 scannerless。
2. 类型名 vs 标识符：默认产出中性 CST，由语义层裁决；钩子只是可选的加速。
3. 可综合子集之外的语法：**文法里直接不收**（以普通语法错误拒绝）。
4. 开始实现：前端 v0.2 已完成（见根目录 README.md）。
