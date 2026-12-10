# zig-hdl — 文法驱动的 HDL 前端（v0.3）

一个 Zig 写的、类似 Verilator 的硬件仿真器的**前端**：
SystemVerilog（可综合子集）的全部语法知识都写在 `grammars/sv_subset.gram` 里，
Zig 代码只是与语言无关的引擎，输出**无损 CST**（每个原始字节都能还原）。

```
                       ┌──────────── 运行时（解释器，改 .gram 立即生效）────────────┐
 .sv ──预处理器──▶ 文本+source map ──DFA 词法器──▶ token ──▶ PEG+Pratt 解释器 ──▶ 无损 CST + 诊断
                                                         └──▶ comptime 生成的解析器 ─┘ （同一份 CST，快 1.6×）
 .gram ──gramc──▶ Grammar IR ──(build.zig: gramc --emit-zig)──▶ sv_subset_ir.zig ──comptime──▶ 生成的解析器
```

## 快速开始

需要 Zig **0.17.1**。本机上 Zig 装在 `.tools/`（被 .gitignore 忽略），在你自己的机器上用系统的 `zig` 即可。

```sh
zig build                                  # zig-out/bin/{zhdl-parse, gramc, zhdl-corpus}
zig build test --summary all               # 单元 + 集成测试 + 语料回归（含差分测试）
zig build corpus                           # 语料逐文件结果表（tests/corpus/manifest.txt）
zig build corpus -- -v                     # 同上，并打印每个失败任务的第一条诊断
zig build bench -Doptimize=ReleaseFast     # 解释器 vs 生成的解析器（整个语料）
zig build emit-ir                          # 把生成的 IR 写到 zig-out/gen/sv_subset_ir.zig 方便查看

# 解析：预处理 → 词法 → 解析，打印诊断（含宏展开链）和 CST，并做往返检查
./zig-out/bin/zhdl-parse grammars/sv_subset.gram tests/counter.sv          # 解释器（运行时读 .gram）
./zig-out/bin/zhdl-parse --generated tests/counter.sv                       # 生成的解析器（不需要 .gram）
./zig-out/bin/zhdl-parse --no-dump -I inc -D SYNTHESIS -D W=8 grammars/sv_subset.gram a.sv b.sv
./zig-out/bin/zhdl-parse -E -I inc grammars/sv_subset.gram a.sv            # 只预处理，打印展开后的文本
./zig-out/bin/gramc grammars/sv_subset.gram --rules                         # 检查文法
```

`zhdl-parse` 选项：`-I dir`、`-D NAME[=VAL]`、`-E`、`--no-translate-off`（不跳过 `// pragma translate_off … translate_on` 之间的代码；默认跳过）、
`--no-pp`、`--generated`、`--no-dump`、`--stats`、`--sv-type-prescan`。多个输入文件共享宏定义（一个编译单元）。
退出码：0 = 无诊断且往返一致；1 = 有错误；2 = 用法错误。

## 当前状态（2026-12-09）

| 部分 | 状态 |
|---|---|
| 预处理器 | `define（参数、默认参数）/`undef/`undefineall、`ifdef/`ifndef/`elsif/`else/`endif（含 1800-2023 的 `` `ifdef (A && !B) ``）、`include（-I、include guard、循环检测、深度限制）、`` ` `` `` 粘贴、`` `" `` 字符串化、`` `\`" ``、续行、-D、`__FILE__`/`__LINE__`；`timescale/`default_nettype/`resetall/`celldefine/`pragma/`line/`begin_keywords 等**记录但不影响解析** |
| source map | 每个 token → (文件, 偏移, 最内层宏展开)；诊断报原始 file:line:col，并逐层打印"in expansion of macro `X` (defined at …), called at …" |
| 文法 | 见 `grammars/sv_subset.gram` 文件头的覆盖清单：package/interface/modport、non-ANSI 端口、generate、function/task、struct/union/enum、各种循环、赋值模式、流运算符、立即/并发断言与 property/sequence 运算符表 …… 145 条规则、174 种 CST 节点 |
| 生成的解析器 | 构建时 `gramc --emit-zig` → comptime 特化；与解释器结果逐字节相同（差分测试覆盖整个语料） |
| 测试 | 12 单元 + 25 集成 + 语料 96 个任务（78 通过、18 按预期拒绝、0 意外）+ 差分 96/96 一致 |
| 速度（ReleaseFast，1.9 MiB 语料） | 词法 239 MiB/s；词法+解析：解释器 21.7 MiB/s，生成的 35.1 MiB/s（1.62×）；预处理 ~31 ms |

## 目录

| 路径 | 内容 |
|---|---|
| `grammars/sv_subset.gram` | 可综合 SV 子集文法（词法、语法、两张 Pratt 运算符表、钩子声明） |
| `src/preproc.zig` | 预处理器：宏、条件编译、include、source map、展开链诊断（语言相关部分在 `Config` 里） |
| `src/frontend.zig` | 串起 预处理→词法→解析；诊断映射；差分比较 `diffResults` |
| `src/ir.zig` | Grammar IR 数据模型（纯数据：扁平数组 + 下标，可序列化） |
| `src/gramc.zig` | 文法编译器：DSL 解析 → 宏展开/降级 → IR；左递归与空循环检查 |
| `src/emit_zig.zig` | IR → Zig 源码（`gramc --emit-zig`） |
| `src/lexgen.zig` / `src/lexer.zig` | 正则 → NFA → DFA / 表驱动词法器 |
| `src/engine.zig` | 解析引擎：`ParserT(G)`；G == null 是解释器，G 为 comptime 文法时是生成的解析器 |
| `src/sv_parser.zig` | 生成的 SV 解析器（`Parser.parse(...)`） |
| `src/cst.zig` | 事件日志 → 扁平 CST；dump；round-trip |
| `src/hooks.zig` / `src/sv_hooks.zig` | 钩子接口 / SV 的 typedef 预扫描（is_type_name） |
| `src/main.zig` / `src/gramc_main.zig` / `src/corpus_main.zig` | CLI：zhdl-parse / gramc / zhdl-corpus（回归 + 差分 + 基准） |
| `tests/frontend_tests.zig` | 集成测试（counter.sv、features.sv、预处理、优先级、恢复、被排除的语法、生成器差分） |
| `tests/features.sv` | v0.3 每个可综合构造至少一次 |
| `tests/pp/` | 预处理器示例（include、宏、展开链诊断） |
| `tests/corpus/` | 回归语料 + `manifest.txt` + `README.md`（来源、commit、许可证） |
| `design/` | 设计期草图（v0.1）；完整设计文档见 Page |

## 已定决策

1. 独立词法器（DFA），不做 scannerless。（2026-12-09）
2. 类型名 vs 标识符：默认中性 CST，由语义层裁决；钩子只是可选的加速。（2026-12-09）
3. 可综合子集之外的语法**不进文法**，以普通语法错误拒绝（保留字表完整，所以报 `found 'initial'`）。（2026-12-09）
4. PEG + Pratt；文法先编译成与引擎无关的 Grammar IR。（2026-12-09）

### v0.3 里我做的边界判断（等 Marv 确认）

- **循环**：收 `for`、`foreach`、`repeat`、`while`、`do…while`（综合工具都接受边界静态可知的情况；
  pulp common_cells 的 `cc_pkg` 在常量函数里就用 `while`）。不收 `forever`。"边界是否静态"留给语义层。
- **系统任务/函数调用**（`$clog2`、`$bits`、`$error`、`$display`……）语法上一律当作普通调用接受——它们是*名字*不是语法；
  哪些可综合由语义层按名字判断。`$error/$fatal` 也接受为模块级 elaboration 任务。
- **字符串字面量**作为常量接受（参数值、`$error("…")` 实参），但 `string` 类型不收。
- **`// pragma translate_off`**（也认 `synopsys`/`synthesis`）：**默认打开**（Marv 2026-12-10 决定），`--no-translate-off` 关闭。
  语料的 `synth` 配置打开了它。
- `default clocking … endclocking` 收（断言需要），一般的 `clocking` 块不收。

## 生成的解析器：为什么是"构建时生成数据 + comptime 特化"

`gramc` 需要分配器、哈希表和 NFA→DFA 子集构造，放进 comptime 会让每次编译都很慢，还会撞到求值分支配额
和"comptime 不能用堆"的限制。所以分两步：

1. `build.zig` 在构建时运行 `gramc --emit-zig`，把 IR 写成纯数据的 Zig 源文件（进构建缓存，改 `.gram` 自动重新生成）；
2. `engine.Generated(&grammar)` 在 comptime 读这份数据：每个表达式、每条规则、每张 Pratt 表各实例化成一个专门的函数，
   `switch`、序列/选择的循环、运算符表全部在编译期展开。

解释器和生成器**共用同一份求值代码**（`engine.zig` 里的 inline 函数 `evalBody/ruleBody/prattBody`），
区别只在三个分派函数（`evalE/rule/pratt`）。所以两者的事件、CST、诊断不可能"慢慢走样"；语料差分测试持续验证这一点。

## DSL 速查

```
rule <- A B / C => Kind ;     序列、有序选择、分支产生节点 Kind
e* e+ e?  &e !e  ^            重复、可选、前瞻、cut（提交到当前分支）
expect(e, "msg")              e 失败 = 硬错误，只有 @recover 能接住
name:e                        CST 字段名
&{ hook(peek) }               语义谓词（调宿主）
@inline @elide @memo @label("x")
@recover(';'+, 'end'+, 'module')   带 + 的同步 token 吃进 Error 节点；不带的只是"停在它前面"
macro comma_list(x) <- x (',' x)* ;
pratt expr (operand = primary) { level left { infix '+' '-' => BinaryExpr } ... }
```

错误恢复的一个惯用法（见文法里的 `bad_module_item`）：`@recover` 只在"有进展后失败"时触发；
对"从第一个 token 就不认识"的条目（`initial`、`#10` …），用 `!结束符 expect(item, "…")` 把零进展失败变成硬错误，
从而报一条诊断、跳过这个条目、继续解析后面的内容。

## 已知限制（v0.3）

- 语义层还没开始：CST 是中性的（类型名/表达式不区分，`WIDTH'(x)` 是宽度还是类型由语义层定）。
- 预处理器：`` `include `MACRO `` 只支持宏体就是文件名的简单情形；`` `line `` 只记录、不改变诊断位置；
  `` `begin_keywords `` 只记录、不切换保留字集合；宏体里的 `` `ifdef `` 在展开时求值（与主流工具一致）。
- 带 `initial`/`final` 的文件按决策 #3 被拒绝：见 `tests/corpus/README.md`（18 个预期失败都是这个原因）。
- 错误恢复是启发式的：一个坏条目之后紧跟的、以标识符开头的条目（如实例化）可能被一起跳过。
- Pratt 的 `none` 结合性按左结合处理（不报 `a < b < c` 链）；钩子参数只支持 `peek`。
- 生成的解析器 ReleaseFast 编译约 1 分钟（Debug 下几秒）。
