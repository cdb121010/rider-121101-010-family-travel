// ============================================================================
// tb_trace_rom : 测试平台专用 128 项合成事件 ROM（非产品代码，不参与综合）。
//   64bit 字 = [63:56] delay  [47:40] type  [39:8] A  [7:0] B/sub
// ============================================================================
`timescale 1ns/1ps
module tb_trace_rom #(
    parameter FILE = "samples/full.hex"
)(
    input  wire [6:0]  address,
    output reg  [63:0] word
);
    reg [63:0] memory [0:127];
    integer    i;
    initial begin
        for (i = 0; i < 128; i = i + 1)
            memory[i] = 64'd0;
        $readmemh(FILE, memory);
    end
    always @(*) word = memory[address];
endmodule
