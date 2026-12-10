# 回归语料（tests/corpus）

真实的开源可综合 SystemVerilog / Verilog 代码，用来检验 **预处理器 + 解析器** 能否吃下实际工程代码。
每个文件都按原样保存（未修改），许可证文本随附。任务清单在 [`manifest.txt`](manifest.txt)。

运行：

```sh
zig build corpus          # 打印逐文件结果表
zig build corpus -- -v    # 同上，并打印每个失败任务的第一条诊断
zig build test            # 也会跑语料（安静模式：只报与预期不符的任务）
```

每个任务 = 一个编译单元：新的预处理器实例 → 预处理 → 词法 → 解析 → 往返检查
（CST 拼回去的文本 == 预处理输出，且每个原始文件的每个字节都被预处理器记录过）。
预期失败的任务也必须产出完整、无损的 CST（错误被包在 Error 节点里）。

## 来源与许可证

下载时间：2026-12-09（Asia/Taipei，UTC+8）。

| 目录 | 上游 | 版本（commit） | 许可证 | 许可证文件 |
|---|---|---|---|---|
| `ibex/` | https://github.com/lowRISC/ibex | `3be5223a8d2700b443bdbb37f9f7a11b4ec65646` | Apache-2.0 | `ibex/LICENSE` |
| `opentitan/` | https://github.com/lowRISC/opentitan（`hw/ip/prim/rtl`） | `a80986c33c485e0fe4cc0dd2852871092c119e2c` | Apache-2.0 | `opentitan/LICENSE` |
| `picorv32/` | https://github.com/YosysHQ/picorv32 | `ef203c2b0a3fb793280f5114941416c425c5b461` | ISC | 写在 `picorv32.v` 文件头里 |
| `common_cells/` | https://github.com/pulp-platform/common_cells | `e73baaec2ca665cd80c3c384e9258e35242b829c` | Solderpad Hardware License v0.51 | `common_cells/LICENSE` |
| `axi/` | https://github.com/pulp-platform/axi | `5210dd43453c63c596d5bad32c4e751dec1396e3` | Solderpad Hardware License v0.51 | `axi/Solderpad_LICENSE` |

文件清单（原始 URL = `https://raw.githubusercontent.com/<repo>/<commit>/<上游路径>`）：

- **ibex**：`rtl/ibex_{pkg,alu,decoder,compressed_decoder,controller,counter,csr,register_file_ff,multdiv_fast,load_store_unit,fetch_fifo,branch_predict,wb_stage}.sv`；
  include：`vendor/lowrisc_ip/ip/prim/rtl/prim_assert*.sv*`、`prim_flop_macros.sv`，
  `vendor/lowrisc_ip/dv/sv/dv_utils/dv_fcov_macros.svh`（存为 `ibex/dv_fcov_macros.svh`）。
- **opentitan**：`hw/ip/prim/rtl/prim_{util_pkg,fifo_sync,count,arbiter_fixed,lfsr,sync_reqack,subreg,onehot_check,packer_fifo}.sv`、`prim_fifo_assert.svh`。
  `prim_assert.sv` 用 Ibex 里 vendored 的同一份（lowRISC 在两个仓库之间同步这些文件）。
- **picorv32**：`picorv32.v`。
- **common_cells**：`src/cc_{pkg,lzc,fifo,rr_arb_tree,onehot_to_bin,popcount,delta_counter,counter,spill_register_flushable,stream_register,lfsr_16bit,cdc_2phase,stream_fork,addr_decode,stream_intf,ecc_encode,plru_tree,stream_xbar,mem_to_banks}.sv`；
  include：`include/common_cells/{registers,assertions}.svh`、`include/common_cells/deprecated/registers.svh`。
- **axi**：`src/axi_{pkg,intf,demux_simple,id_prepend,cut}.sv`；include：`include/axi/{typedef,assign,port}.svh`。

## 配置

| 配置 | 选项 | 含义 |
|---|---|---|
| `synth` | `-DSYNTHESIS` | 综合工具看到的样子：断言宏展开为空，`// pragma translate_off` 包住的仿真代码被跳过 |
| `formal` | （无） | 断言宏展开成真正的 `assert/assume/cover property`，覆盖并发断言语法 |
| `nopragma` | `--no-translate-off`（axi 3 个文件） | 关闭 translate_off pragma 处理，参数检查的 `initial` 块保留 → 预期失败；覆盖关闭开关 |
| `default` / `extregs` | PicoRV32 专用 | 默认配置 / `-DPICORV32_REGS=picorv32_regs`（外部寄存器堆，ASIC 流程用） |

## 当前结果（v0.3）

96 个任务：**78 个无诊断通过**，18 个按预期失败，0 个意外。

2026-12-10 Marv 决定 translate_off 默认打开：axi 的 3 个 `formal` 任务因此从预期失败变为通过；另加 3 个 `nopragma` 任务（`--no-translate-off`）仍然预期失败。

所有 18 个预期失败都是同一类原因：代码里含有 **`initial` / `final` 块**，按 Marv 的决策 #3
（不可综合的语法不进文法）被拒绝。它们来自：

- lowRISC / pulp 的 `ASSERT_INIT`、`ASSERT_FINAL` 宏（`formal` 配置下展开成 `initial begin assert … end` / `final …`）；
- pulp axi 里用 `// pragma translate_off` 包住的参数检查 `initial` 块（只在 `nopragma` 配置、即 `--no-translate-off` 时）；
- PicoRV32 默认配置下用 `initial` 给寄存器堆清零（FPGA 初值写法）。

这些文件在 `synth` 配置（或 PicoRV32 的 `extregs` 配置）下全部通过。
