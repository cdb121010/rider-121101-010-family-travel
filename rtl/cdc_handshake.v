// ============================================================================
// cdc_handshake : 4 相握手数据跨越通道。
//
//   源域 (src_clk)：src_valid 脉冲一拍且 src_data 当拍稳定 -> 本模块锁存数据
//                   并拉高 src_req；src_ready 为高表示通道空闲可接单。
//   目的域 (dst_clk)：同步 req，dst_valid 脉冲一拍，dst_data 稳定，
//                     dst_ready 由目的域单周期反压（默认立即接收）。
//
// 数据在整个握手期间保持不变，因此无需异步 FIFO / 格雷码；4 相握手保证
// 任意频率比下数据只被采样一次。
// ============================================================================
`timescale 1ns/1ps
module cdc_handshake #(
    parameter integer DATA_W = 40
)(
    // 源时钟域
    input  wire              src_clk,
    input  wire             src_rst_n,
    input  wire             src_valid,
    output wire             src_ready,
    input  wire [DATA_W-1:0] src_data,

    // 目的时钟域
    input  wire             dst_clk,
    input  wire             dst_rst_n,
    output wire             dst_valid,
    input  wire             dst_ready,
    output wire [DATA_W-1:0] dst_data
);

    // ------------------------------------------------------------------ 源域
    localparam [1:0] S_IDLE = 2'd0,
                     S_REQ  = 2'd1,
                     S_WACK = 2'd2;

    reg [1:0]        src_state;
    reg              src_req;
    reg [DATA_W-1:0] src_hold;

    wire ack_sync;
    wire req_sync;
    reg  dst_ack;
    reg  dst_v;
    reg [DATA_W-1:0] dst_hold;

    sync_bits #(.STAGES(2)) u_ack_sync (
        .dst_clk   (src_clk),
        .dst_rst_n (src_rst_n),
        .din       (dst_ack),
        .dout      (ack_sync)
    );

    always @(posedge src_clk or negedge src_rst_n) begin
        if (!src_rst_n) begin
            src_state <= S_IDLE;
            src_req   <= 1'b0;
            src_hold  <= {DATA_W{1'b0}};
        end else begin
            case (src_state)
                S_IDLE: begin
                    if (src_valid) begin
                        src_hold  <= src_data;
                        src_req   <= 1'b1;
                        src_state <= S_REQ;
                    end
                end
                S_REQ: begin
                    if (ack_sync) begin
                        src_req   <= 1'b0;
                        src_state <= S_WACK;
                    end
                end
                S_WACK: begin
                    if (!ack_sync)
                        src_state <= S_IDLE;
                end
                default: begin
                    src_state <= S_IDLE;
                    src_req   <= 1'b0;
                end
            endcase
        end
    end

    assign src_ready = (src_state == S_IDLE);

    // ------------------------------------------------------------------ 目的域
    sync_bits #(.STAGES(2)) u_req_sync (
        .dst_clk   (dst_clk),
        .dst_rst_n (dst_rst_n),
        .din       (src_req),
        .dout      (req_sync)
    );

    always @(posedge dst_clk or negedge dst_rst_n) begin
        if (!dst_rst_n) begin
            dst_ack  <= 1'b0;
            dst_v    <= 1'b0;
            dst_hold <= {DATA_W{1'b0}};
        end else begin
            dst_v <= 1'b0;                       // 默认单周期脉冲
            if (req_sync && !dst_ack) begin
                dst_ack  <= 1'b1;
                dst_hold <= src_hold;            // req 为高期间数据保持稳定
                if (dst_ready)
                    dst_v <= 1'b1;
            end else if (!req_sync && dst_ack) begin
                dst_ack <= 1'b0;
            end
        end
    end

    assign dst_valid = dst_v;
    assign dst_data  = dst_hold;

endmodule
