# zig-hdl — 文法驱动的 HDL 前端（v0.2）

一个 Zig 写的、类似 Verilator 的硬件仿真器的**前端**：
SystemVerilog（可综合子集）的全部语法知识都写在 `grammars/sv_subset.gram` 里，
Zig 代码只是一个与语言无关的引擎（文法编译器 + DFA 词法器 + PEG/Pratt 解释器），输出**无损 CST**。

```
.gram ──gramc──▶ Grammar IR ─┬─▶ DFA 词法器 ──▶ token 流 ─┐
                             └─▶ PEG + Pratt 解释器 ◀─────┘ ──▶ 无损 CST (+ 诊断)
```

## 快速开始

需要 Zig **0.17.1**（std 的 Io/Writer API 依赖这个版本）。

```sh
zig build                    # 产出 zig-out/bin/zhdl-parse 和 zig-out/bin/gramc
zig build test --summary all # 单元测试 + 集成测试

# 检查文法（不解析输入）
./zig-out/bin/gramc grammars/sv_subset.gram --rules

# 解析一个 .sv：打印 CST、诊断，并做逐字节往返检查
./zig-out/bin/zhdl-parse grammars/sv_subset.gram tests/counter.sv
./zig-out/bin/zhdl-parse --no-dump --stats grammars/sv_subset.gram tests/counter.sv
./zig-out/bin/zhdl-parse --sv-type-prescan grammars/sv_subset.gram some.sv   # 启用 typedef 预扫描钩子

# 或者
zig build run -- grammars/sv_subset.gram tests/counter.sv
```

文法在运行时编译（解释器模式），**改 `.gram` 不需要重新编译 Zig 代码**。
退出码：0 = 无诊断且往返一致；1 = 有错误；2 = 用法错误。

## 目录

| 路径 | 内容 |
|---|---|
| `grammars/sv_subset.gram` | 可综合 SV 子集文法（词法、语法、完整 IEEE 1800 §11.3.2 优先级表、钩子声明） |
| `src/ir.zig` | Grammar IR 数据模型（扁平数组 + 下标）、Pratt 绑定力 |
| `src/gramc.zig` | 文法编译器：DSL 解析 → 宏展开/降级 → IR；左递归与空循环检查 |
| `src/lexgen.zig` | 词法正则 → Thompson NFA → 子集构造 DFA |
| `src/lexer.zig` | 表驱动词法器：最长匹配、关键字查表、trivia 挂到下一个 token |
| `src/engine.zig` | 解释器：PEG 全部算子、cut、expect、钩子、Pratt、选择性 memo、最远失败报错、错误恢复 |
| `src/cst.zig` | 事件日志 → 扁平 CST；dump；round-trip |
| `src/hooks.zig` / `src/sv_hooks.zig` | 钩子接口 / SV 的 typedef 预扫描（is_type_name） |
| `src/main.zig` / `src/gramc_main.zig` | 两个 CLI |
| `tests/counter.sv`、`tests/frontend_tests.zig` | 集成测试 |
| `design/` | 设计期草图（v0.1），完整设计文档见 Page |

## 已定决策（2026-12-09）
1. 独立词法器（DFA），不做 scannerless。
2. 类型名 vs 标识符：默认中性 CST，由语义层裁决；钩子只是可选的加速。
3. 可综合子集之外的语法**不进文法**，以普通语法错误拒绝（保留字表是完整的，所以报 `found 'initial'`）。
4. PEG + Pratt；文法先编译成与引擎无关的 Grammar IR。

## DSL 速查

```
rule <- A B / C => Kind ;     序列、有序选择、分支产生节点 Kind
e* e+ e?  &e !e  ^            重复、可选、前瞻、cut（提交到当前分支）
expect(e, "msg")              e 失败 = 硬错误，只有 @recover 能接住
name:e                        CST 字段名
&{ hook(peek) }               语义谓词（调宿主）
@inline @elide @memo @label("x") @recover(';', 'endmodule')
macro comma_list(x) <- x (',' x)* ;
pratt expr (operand = primary) { level left { infix '+' '-' => BinaryExpr } ... }
```
细节（cut/expect 语义、恢复规则、CST 注解）见设计文档，以及 `src/engine.zig` 顶部注释。

## 已知限制（v0.2）
- 只有解释器；comptime 生成专用解析器尚未开始。
- 没有预处理器：`` `define ``/`` `timescale `` 等反引号指令目前是词法错误。
- 文法只覆盖：module（ANSI 端口、#(...) 参数）、net/变量声明、assign、always*/if/case、实例化、typedef、表达式。
  尚无 generate、for、function/task、struct/enum、interface/package、non-ANSI 端口、断言。
- 钩子参数只支持 `peek`；Pratt 的 `none` 结合性目前按左结合处理（不报 `a < b < c` 链）。
- 错误恢复是启发式的：例如 module 里的 `initial` 会让整个 module 变成一个 Error 节点（诊断本身是准确的）。
- 单文件：token 里还没有 file id / 宏展开信息（等预处理器一起做）。
