// ============================================================================
// travel_benefit_top : 骑手家庭出行福利预订控制顶层。
//
//   家庭控制域 (clk) ：family_roster + order_engine + nv_store
//   服务商域 (p_clk) ：座位回执、退款回执经 4 相握手 cdc_handshake 进入
//
// 服务商回执包 42bit：
//   [41:10] 32bit 成员令牌
//   [9:8]   kind（座位：1=确认 2=候补 3=拒绝；退款固定 4'hA）
//   [7:0]   订单代际 gen
// 退款金额由独立 16bit 握手通道随包给出。
// ============================================================================
`timescale 1ns/1ps
module travel_benefit_top #(
    parameter integer WINDOW_TICKS = 1024
)(
    // ---- 家庭控制域 ----
    input  wire        clk,
    input  wire        rst_n,
    input  wire        por_n,          // 上电复位：同时清零 NV 备份域

    // 名单更新
    input  wire        roster_valid,
    input  wire [1:0]  roster_slot,
    input  wire        roster_remove,
    input  wire [31:0] roster_token,

    // 命令通道
    input  wire        cmd_valid,
    output wire        cmd_ready,
    input  wire [3:0]  cmd_op,
    input  wire [31:0] cmd_arg_a,
    input  wire [7:0]  cmd_arg_b,
    output wire        cmd_error,
    output wire [7:0]  cmd_ecode,

    // ---- 服务商域 ----
    input  wire        p_clk,
    input  wire        p_rst_n,
    input  wire        p_seat_valid,
    output wire        p_seat_ready,
    input  wire [41:0] p_seat_packet,
    input  wire        p_refund_valid,
    output wire        p_refund_ready,
    input  wire [41:0] p_refund_packet,
    input  wire [15:0] p_refund_amount,

    // ---- NV 流水查询（家庭域读出） ----
    input  wire [4:0]  nv_evt_addr,
    output wire [47:0] nv_evt_rdata,
    output wire [4:0]  nv_evt_wptr,
    output wire [5:0]  nv_evt_count,

    // ---- 状态 / 调试 ----
    output wire        boot_done,
    output wire [2:0]  ledger_reserved,
    output wire [2:0]  ledger_ticketed,
    output wire [2:0]  ledger_pending,
    output wire [2:0]  ledger_free,
    output wire [7:0]  cur_gen,
    output wire [11:0] timestamp,
    output wire [11:0] dbg_slot_state0,
    output wire [11:0] dbg_slot_state1,
    output wire [5:0]  dbg_order_state,
    output wire [7:0]  roster_version,
    output wire [3:0]  roster_slots_valid
);

    // ------------------------------------------------ 名单
    wire [31:0] r_tok0, r_tok1, r_tok2, r_tok3;
    wire [3:0]  r_valid;
    wire [7:0]  r_version;

    family_roster u_roster (
        .clk        (clk),
        .rst_n      (rst_n),
        .upd_valid  (roster_valid),
        .upd_slot   (roster_slot),
        .upd_remove (roster_remove),
        .upd_token  (roster_token),
        .q_token    (32'd0),
        .q_found    (),
        .q_slot     (),
        .slot_token0(r_tok0),
        .slot_token1(r_tok1),
        .slot_token2(r_tok2),
        .slot_token3(r_tok3),
        .slot_valid (r_valid),
        .version    (r_version)
    );

    // ------------------------------------------------ CDC：座位回执
    wire        seat_dv;
    wire [41:0] seat_dp;
    cdc_handshake #(.DATA_W(42)) u_cdc_seat (
        .src_clk   (p_clk),
        .src_rst_n (p_rst_n),
        .src_valid (p_seat_valid),
        .src_ready (p_seat_ready),
        .src_data  (p_seat_packet),
        .dst_clk   (clk),
        .dst_rst_n (rst_n),
        .dst_valid (seat_dv),
        .dst_ready (1'b1),
        .dst_data  (seat_dp)
    );

    // ------------------------------------------------ CDC：退款回执
    wire        refund_dv;
    wire [41:0] refund_dp;
    cdc_handshake #(.DATA_W(42)) u_cdc_refund (
        .src_clk   (p_clk),
        .src_rst_n (p_rst_n),
        .src_valid (p_refund_valid),
        .src_ready (p_refund_ready),
        .src_data  (p_refund_packet),
        .dst_clk   (clk),
        .dst_rst_n (rst_n),
        .dst_valid (refund_dv),
        .dst_ready (1'b1),
        .dst_data  (refund_dp)
    );

    // 退款金额随第二握手通道跨越，与退款包同拍到达目的域
    wire [15:0] refund_amount_d;
    cdc_handshake #(.DATA_W(16)) u_cdc_amount (
        .src_clk   (p_clk),
        .src_rst_n (p_rst_n),
        .src_valid (p_refund_valid),
        .src_ready (),
        .src_data  (p_refund_amount),
        .dst_clk   (clk),
        .dst_rst_n (rst_n),
        .dst_valid (),
        .dst_ready (1'b1),
        .dst_data  (refund_amount_d)
    );

    // ------------------------------------------------ 引擎回执解析
    // 包布局 [41:10]=token [9:8]=kind [7:0]=gen
    wire [1:0]  rsp_kind     = seat_dp[9:8];
    wire [7:0]  rsp_gen      = seat_dp[7:0];
    wire [31:0] rsp_token    = seat_dp[41:10];
    wire [7:0]  refund_gen   = refund_dp[7:0];
    wire [31:0] refund_token = refund_dp[41:10];

    // ------------------------------------------------ NV 存储
    wire        nv_evt_wr;
    wire [3:0]  nv_evt_type;
    wire [11:0] nv_evt_ts;
    wire [7:0]  nv_evt_genslot;
    wire [7:0]  nv_evt_code;
    wire [15:0] nv_evt_amount;
    wire        nv_ord_wr;
    wire        nv_ord_slot;
    wire [191:0] nv_ord_wdata;
    wire [191:0] nv_ord_rdata;
    wire         nv_ord_raddr;

    nv_store u_nv (
        .por_clk       (clk),
        .por_n         (por_n),
        .evt_wr        (nv_evt_wr),
        .evt_type      (nv_evt_type),
        .evt_timestamp (nv_evt_ts),
        .evt_genslot   (nv_evt_genslot),
        .evt_code      (nv_evt_code),
        .evt_amount    (nv_evt_amount),
        .evt_addr      (nv_evt_addr),
        .evt_rdata     (nv_evt_rdata),
        .ord_wr        (nv_ord_wr),
        .ord_slot      (nv_ord_slot),
        .ord_wdata     (nv_ord_wdata),
        .ord_raddr     (nv_ord_raddr),
        .ord_rdata     (nv_ord_rdata),
        .evt_wptr      (nv_evt_wptr),
        .evt_count     (nv_evt_count)
    );

    // ------------------------------------------------ 预订引擎
    wire rsp_reject;

    order_engine #(.WINDOW_TICKS(WINDOW_TICKS)) u_engine (
        .clk            (clk),
        .rst_n          (rst_n),
        .cmd_valid      (cmd_valid),
        .cmd_ready      (cmd_ready),
        .cmd_op         (cmd_op),
        .cmd_arg_a      (cmd_arg_a),
        .cmd_arg_b      (cmd_arg_b),
        .cmd_error      (cmd_error),
        .cmd_ecode      (cmd_ecode),
        .r_tok0         (r_tok0),
        .r_tok1         (r_tok1),
        .r_tok2         (r_tok2),
        .r_tok3         (r_tok3),
        .r_valid        (r_valid),
        .r_version      (r_version),
        .rsp_valid      (seat_dv),
        .rsp_kind       (rsp_kind),
        .rsp_token      (rsp_token),
        .rsp_gen        (rsp_gen),
        .rsp_reject     (rsp_reject),
        .refund_valid   (refund_dv),
        .refund_token   (refund_token),
        .refund_gen     (refund_gen),
        .refund_amount  (refund_amount_d),
        .nv_evt_wr      (nv_evt_wr),
        .nv_evt_type    (nv_evt_type),
        .nv_evt_ts      (nv_evt_ts),
        .nv_evt_genslot (nv_evt_genslot),
        .nv_evt_code    (nv_evt_code),
        .nv_evt_amount  (nv_evt_amount),
        .nv_ord_wr      (nv_ord_wr),
        .nv_ord_slot    (nv_ord_slot),
        .nv_ord_wdata   (nv_ord_wdata),
        .nv_ord_rdata   (nv_ord_rdata),
        .nv_ord_raddr   (nv_ord_raddr),
        .boot_done      (boot_done),
        .ledger_reserved(ledger_reserved),
        .ledger_ticketed(ledger_ticketed),
        .ledger_pending (ledger_pending),
        .ledger_free    (ledger_free),
        .cur_gen        (cur_gen),
        .timestamp      (timestamp),
        .dbg_slot_state0(dbg_slot_state0),
        .dbg_slot_state1(dbg_slot_state1),
        .dbg_order_state(dbg_order_state)
    );

    assign roster_version     = r_version;
    assign roster_slots_valid = r_valid;

endmodule
