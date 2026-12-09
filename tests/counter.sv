// counter.sv — 一个小的可综合计数器，用来跑通整条前端链路。
/* 覆盖：#(...) 参数端口、ANSI 端口、always_ff + 非阻塞赋值 + if/else、
   always_comb + case、连续赋值、以及一些考验优先级的表达式。 */
(* keep_hierarchy = "yes" *)
module counter #(
  parameter int WIDTH = 8,
  parameter [WIDTH-1:0] STEP = 1
) (
  input  logic             clk,
  input  logic             rst_n,
  input  logic             en,
  input  logic [WIDTH-1:0] load_val,
  input  logic             load,
  output logic [WIDTH-1:0] q,
  output logic             wrap,
  output logic             parity
);

  logic [WIDTH-1:0] next_q;
  wire  [WIDTH-1:0] a, b, c;

  // 优先级：a + b * c == a + (b * c)；?: 是右结合
  assign a = q + STEP * 2;
  assign b = (q >> 1) | {1'b0, q[WIDTH-2:0]};
  assign c = load ? load_val : en ? next_q : q;
  assign wrap   = &q && en;            // 归约与 && 混用
  assign parity = ^q ^ ~|b;            // 一元归约 vs 二元 ^

  always_comb begin
    next_q = q + STEP;
    if (q >= {WIDTH{1'b1}} - STEP + 1 && !load)
      next_q = '0;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)
      q <= '0;
    else if (load)
      q <= load_val;
    else begin
      case (q[1:0])
        2'b00, 2'b01: q <= c;
        2'b10:        q <= next_q - 1;
        default:      q <= q;
      endcase
    end
  end

endmodule : counter
