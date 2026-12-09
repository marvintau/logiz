// features.sv — v0.3 文法覆盖用例：每个可综合构造至少出现一次（见 tests/frontend_tests.zig）
package bus_pkg;
  typedef enum logic [1:0] { IDLE = 2'd0, BUSY, DONE[2] } state_e;
  typedef struct packed { logic [7:0] addr; logic [31:0] data; } req_t;
  typedef union packed { logic [31:0] word; logic [3:0][7:0] bytes; } word_u;
  typedef struct { int unsigned count; bit flag; } stats_t;   // unpacked struct
  localparam int unsigned Width = 32;
  parameter type data_t = logic [Width-1:0];
  function automatic int unsigned clog2_plus1(input int unsigned n);
    int unsigned r;
    r = 0;
    while ((1 << r) < n) r++;
    return r + 1;
  endfunction
  export bus_pkg::*;
endpackage

interface bus_if #(parameter int W = 8) (input logic clk);
  logic [W-1:0] data;
  logic         valid, ready;
  modport master (output data, valid, input ready, clk);
  modport slave  (input data, valid, clk, output ready);
endinterface

module legacy (clk, rst_n, d, q);    // non-ANSI 端口
  input clk, rst_n;
  input [3:0] d;
  output reg [3:0] q;
  always @(posedge clk or negedge rst_n)
    if (!rst_n) q <= 4'b0; else q <= d;
endmodule

module top
  import bus_pkg::*;
#(
  parameter int unsigned N = 4,
  parameter type T = logic [7:0],
  localparam int LogN = $clog2(N)
) (
  input  logic          clk_i,
  input  logic          rst_ni,
  bus_if.slave          bus,
  input  req_t          req_i,
  output logic [N-1:0]  grant_o,
  output word_u         word_o
);
  genvar g;
  state_e state_q, state_d;
  logic [31:0] mem [4];
  logic [N-1:0] req_vec;
  logic [7:0] lat_q;

  // generate for / if / case，带标签
  for (genvar i = 0; i < N; i++) begin : g_grant
    assign grant_o[i] = req_vec[i] & ~|req_vec[i-1:0];
  end
  generate
    if (N > 2) begin : g_big
      assign req_vec = {N{1'b1}};
    end else if (N == 2) begin : g_two
      assign req_vec = 2'b11;
    end else begin : g_small
      assign req_vec = '1;
    end
    case (LogN)
      0: begin : g_c0 end
      1, 2: assign word_o = '{word: 32'hDEAD_BEEF};
      default: assign word_o = '0;
    endcase
  endgenerate

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_state
    if (!rst_ni) state_q <= IDLE;
    else         state_q <= state_d;
  end

  always_comb begin
    state_d = state_q;
    unique case (state_q)
      IDLE:    if (bus.valid) state_d = BUSY;
      BUSY:    state_d = DONE0;
      default: state_d = IDLE;
    endcase
    priority casez (req_i.addr)
      8'b1???_????: state_d = BUSY;
      default: ;
    endcase
    unique0 case (req_i.addr) inside
      [8'h00:8'h0F]: state_d = IDLE;
      8'hFF:         state_d = DONE1;
    endcase
    casex (req_i.data[3:0])
      4'b1x0x: state_d = IDLE;
      default: ;
    endcase
  end

  always_latch begin
    if (bus.valid) lat_q = req_i.data[7:0];
  end

  // 表达式：拼接、复制、流运算符、part-select、赋值模式、cast、inside、系统函数
  logic [31:0] a, b, c;
  logic [7:0]  bytes [4];
  stats_t      st;
  assign a = {req_i.data[31:16], req_i.data[15 -: 8], req_i.data[0 +: 8]};
  assign b = {<<8{a}};
  assign c = {>>{a}} ^ {2{a[15:0]}} + 32'(LogN) + int'(N) + T'(a) + $bits(T);
  assign st = '{count: 3, default: '0};
  assign bus.ready = (state_q inside {IDLE, [BUSY:DONE1]}) ? 1'b1 : 1'b0;

  function automatic logic [7:0] parity(input logic [31:0] x);
    logic [7:0] p;
    p = '0;
    for (int k = 0; k < 4; k++) p[k] = ^x[k*8 +: 8];
    foreach (bytes[j]) p ^= bytes[j];
    repeat (2) p = p << 1;
    do p = p - 1; while (p > 8'd200);
    return p;
  endfunction

  task automatic bump(inout logic [7:0] v);
    v += 8'd1;
  endtask

  // 实例化：命名 / 位置 / .* / 参数覆盖 / 数组实例
  legacy u_legacy (.clk(clk_i), .rst_n(rst_ni), .d(a[3:0]), .q());
  legacy u_pos (clk_i, rst_ni, b[3:0], );
  sub #(.W(8), .T(logic [3:0])) u_sub [1:0] (.*);
  sub #(16) u_sub2 (.clk_i, .data_i(c[15:0]));

  // 断言：立即 / deferred / 并发 / property / sequence / default clocking & disable
  default clocking cb @(posedge clk_i); endclocking
  default disable iff (!rst_ni);

  sequence s_handshake(v, r);
    v ##[1:3] r;
  endsequence

  property p_req_gnt;
    @(posedge clk_i) disable iff (!rst_ni)
      bus.valid && !bus.ready |=> s_handshake(bus.valid, bus.ready);
  endproperty

  ValidKnown: assert property (@(posedge clk_i) !$isunknown(bus.valid))
    else $error("valid is X");
  ReqGnt: assert property (p_req_gnt);
  assume property (@(posedge clk_i) req_i.addr != 8'hFF);
  cover property (@(posedge clk_i) state_q == BUSY ##1 state_q == DONE0 [*2] ##1 state_q == IDLE);
  NoGlitch: assert property (@(posedge clk_i) $rose(bus.valid) |-> bus.valid throughout (bus.ready [->1]));

  always_comb begin
    assert (N > 0) else $error("N must be positive");
    a_final: assert final (state_d != DONE1 || bus.valid);
    cover #0 (state_d == BUSY);
  end

  if (N == 0) begin : g_check
    $error("N must not be zero");
  end
endmodule : top
