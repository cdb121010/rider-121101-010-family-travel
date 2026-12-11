// ============================================================================
// family_roster : 骑手 + 最多 3 名家属的版本化名单（家庭控制时钟域）。
//
//   - 槽 0 固定为骑手本人，只可换令牌、永不可移除；
//   - 槽 1..3 为家属，可更新/移除；
//   - 每次有效更新 version 加 1，订单只在申请时快照名单版本，之后名单
//     如何变化都不影响已锁票订单（现场永远看得到原同行人）；
//   - contains 为组合查询，订单引擎用它核对回执令牌是否属于当前名单。
// ============================================================================
`timescale 1ns/1ps
module family_roster (
    input  wire        clk,
    input  wire        rst_n,

    // 更新接口（单周期脉冲）
    input  wire        upd_valid,
    input  wire [1:0]  upd_slot,        // 0..3
    input  wire        upd_remove,      // 1=移除（槽0忽略该请求）
    input  wire [31:0] upd_token,

    // 查询接口
    input  wire [31:0] q_token,
    output reg         q_found,
    output reg  [1:0]  q_slot,

    output reg  [31:0] slot_token0,
    output reg  [31:0] slot_token1,
    output reg  [31:0] slot_token2,
    output reg  [31:0] slot_token3,
    output reg  [3:0]  slot_valid,
    output reg  [7:0]  version
);

    reg [31:0] tokens [0:3];
    integer    i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i = 0; i < 4; i = i + 1)
                tokens[i] <= 32'd0;
            slot_valid <= 4'b0001;           // 骑手槽始终有效
            version    <= 8'd0;
        end else if (upd_valid) begin
            if (upd_remove) begin
                if (upd_slot != 2'd0) begin
                    tokens[upd_slot] <= 32'd0;
                    slot_valid[upd_slot] <= 1'b0;
                    version <= version + 8'd1;
                end
            end else begin
                tokens[upd_slot] <= upd_token;
                slot_valid[upd_slot] <= 1'b1;
                version <= version + 8'd1;
            end
        end
    end

    always @(*) begin
        q_found = 1'b0;
        q_slot  = 2'd0;
        for (i = 0; i < 4; i = i + 1) begin
            if (slot_valid[i] && (tokens[i] == q_token) && (q_token != 32'd0)) begin
                q_found = 1'b1;
                q_slot  = i[1:0];
            end
        end
    end

    always @(*) begin
        slot_token0 = tokens[0];
        slot_token1 = tokens[1];
        slot_token2 = tokens[2];
        slot_token3 = tokens[3];
    end

endmodule
