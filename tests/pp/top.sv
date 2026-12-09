`timescale 1ns/1ps
`include "defs.svh"
`include "defs.svh"
module top (input logic clk, output logic [`WIDTH-1:0] y);
  `REG(cnt);
`ifdef USE_BAD
  `define BAD(x) (x +)
  assign y = `BAD(cnt_q);
`else
  assign y = cnt_q;
`endif
  always_ff @(posedge clk) cnt_q <= cnt_q + 1;
endmodule
