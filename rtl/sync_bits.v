// ============================================================================
// sync_bits : 两级触发器同步器，用于单比特控制信号的异步时钟域跨越。
//             数据本身必须随握手请求保持稳定，见 cdc_handshake。
// 可综合：纯触发器链，无锁存器。
// ============================================================================
`timescale 1ns/1ps
module sync_bits #(
    parameter integer STAGES = 2
)(
    input  wire dst_clk,
    input  wire dst_rst_n,   // 目标域异步低有效复位
    input  wire din,
    output wire dout
);
    reg [STAGES-1:0] sync_q;

    always @(posedge dst_clk or negedge dst_rst_n) begin
        if (!dst_rst_n)
            sync_q <= {STAGES{1'b0}};
        else
            sync_q <= {sync_q[STAGES-2:0], din};
    end

    assign dout = sync_q[STAGES-1];
endmodule
