// ============================================================================
// nv_store : 备份电源域非易失存储模型（可综合寄存器堆，仅 por_n 清零）。
//
//   事件流水 EVT_DEPTH x 48bit，循环覆盖；每条记录：
//     [47:44] type   [43:32] timestamp   [31:24] gen/slot
//     [23:16] code   [15:0]  amount
//   订单表 2 x 192bit（最多两笔在途订单），每表项：
//     [31:0]    token0   [63:32]  token1  [95:64]  token2  [127:96] token3
//     [139:128] 每席 3 位状态（4 席共 12 位）
//     [142:140] order_state   [150:143] gen
//     [158:151] roster_ver    [191:159] 保留
//
// 普通功能复位 (rst_n) 不接本模块；断电/上电由 por_n 模拟。
// 读出为纯组合逻辑，写入在 por_clk 上升沿生效。
// ============================================================================
`timescale 1ns/1ps
module nv_store #(
    parameter integer EVT_DEPTH = 32,
    parameter integer ORD_SLOTS = 2
)(
    input  wire        por_clk,
    input  wire        por_n,          // 仅上电复位有效

    // 事件写口
    input  wire        evt_wr,
    input  wire [3:0]  evt_type,
    input  wire [11:0] evt_timestamp,
    input  wire [7:0]  evt_genslot,
    input  wire [7:0]  evt_code,
    input  wire [15:0] evt_amount,

    // 事件读口
    input  wire [4:0]  evt_addr,
    output wire [47:0] evt_rdata,

    // 订单表写口
    input  wire              ord_wr,
    input  wire              ord_slot,
    input  wire [191:0]      ord_wdata,
    // 订单表读口
    input  wire              ord_raddr,
    output wire [191:0]      ord_rdata,

    output wire [4:0]  evt_wptr,
    output wire [5:0]  evt_count
);

    reg [47:0]  events [0:EVT_DEPTH-1];
    reg [191:0] orders [0:ORD_SLOTS-1];
    reg [4:0]   wptr;
    reg [5:0]   count;
    integer     k;

    always @(posedge por_clk or negedge por_n) begin
        if (!por_n) begin
            for (k = 0; k < EVT_DEPTH; k = k + 1)
                events[k] <= 48'd0;
            for (k = 0; k < ORD_SLOTS; k = k + 1)
                orders[k] <= 192'd0;
            wptr  <= 5'd0;
            count <= 6'd0;
        end else begin
            if (evt_wr) begin
                events[wptr] <= {evt_type, evt_timestamp, evt_genslot,
                                 evt_code, evt_amount};
                wptr  <= wptr + 5'd1;
                if (count < EVT_DEPTH)
                    count <= count + 6'd1;
            end
            if (ord_wr)
                orders[ord_slot] <= ord_wdata;
        end
    end

    assign evt_rdata = events[evt_addr];
    assign ord_rdata = orders[ord_raddr];
    assign evt_wptr  = wptr;
    assign evt_count = count;

endmodule
