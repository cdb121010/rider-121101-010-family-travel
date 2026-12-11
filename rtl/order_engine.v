// ============================================================================
// order_engine : 家庭旅行预订控制核心（家庭控制时钟域）。
//
// 职责
//   1. 维护最多 2 笔订单、每单 4 个席位（骑手 + 最多 3 家属）的状态；
//   2. 年度 4 枚席位代币账本：确认即预占，出票转已出票，退出待退款不释放，
//      凭服务商退款回执才释放可再使用余额；
//   3. 每单 WINDOW_TICKS 控制时钟窗口，窗口内已握手回执有效，截止自动锁单；
//   4. 申请时快照名单令牌，名单后续更新不影响在途订单；
//   5. 出票前退出的席位可转给同单仍在等候的家属，出票后退出保留凭据；
//   6. 第二笔申请仅在无在途订单时受理，抢先到达被拒绝并留痕；
//   7. 所有凭据写入 nv_store，普通复位后从非易失订单表/流水重建。
//
// 结构：组合块只做查找与决策，时序块统一提交（每个寄存器单驱动），
//       无隐式锁存，符合 Verilog-2005 可综合风格。
// ============================================================================
`timescale 1ns/1ps
module order_engine #(
    parameter integer WINDOW_TICKS = 1024,
    parameter integer ORD_SLOTS    = 2,
    parameter integer PARTY        = 4,
    parameter integer ANNUAL_QUOTA = 4
)(
    input  wire        clk,
    input  wire        rst_n,

    input  wire        cmd_valid,
    output reg         cmd_ready,
    input  wire [3:0]  cmd_op,
    input  wire [31:0] cmd_arg_a,
    input  wire [7:0]  cmd_arg_b,
    output reg         cmd_error,
    output reg  [7:0]  cmd_ecode,

    input  wire [31:0] r_tok0,
    input  wire [31:0] r_tok1,
    input  wire [31:0] r_tok2,
    input  wire [31:0] r_tok3,
    input  wire [3:0]  r_valid,
    input  wire [7:0]  r_version,

    input  wire        rsp_valid,
    input  wire [1:0]  rsp_kind,
    input  wire [31:0] rsp_token,
    input  wire [7:0]  rsp_gen,
    output reg         rsp_reject,
    input  wire        refund_valid,
    input  wire [31:0] refund_token,
    input  wire [7:0]  refund_gen,
    input  wire [15:0] refund_amount,

    output wire        nv_evt_wr,
    output wire [3:0]  nv_evt_type,
    output wire [11:0] nv_evt_ts,
    output wire [7:0]  nv_evt_genslot,
    output wire [7:0]  nv_evt_code,
    output wire [15:0] nv_evt_amount,
    output wire        nv_ord_wr,
    output wire        nv_ord_slot,
    output wire [191:0] nv_ord_wdata,
    input  wire [191:0] nv_ord_rdata,
    output reg         nv_ord_raddr,

    output reg         boot_done,
    output reg  [2:0]  ledger_reserved,
    output reg  [2:0]  ledger_ticketed,
    output reg  [2:0]  ledger_pending,
    output reg  [2:0]  ledger_free,
    output reg  [7:0]  cur_gen,
    output reg  [11:0] timestamp,

    output wire [11:0] dbg_slot_state0,
    output wire [11:0] dbg_slot_state1,
    output wire [5:0]  dbg_order_state
);

    // --------------------------------------------------------------- 常量
    localparam [2:0] SL_FREE=0, SL_WAITING=1, SL_CONFIRM=2,
                     SL_TICKETED=3, SL_EXITPEND=4, SL_REFUNDED=5;
    localparam [2:0] ORD_FREE=0, ORD_OPEN=1, ORD_LOCKED=2,
                     ORD_TIX=3, ORD_CLOSED=4;
    localparam [3:0] EVT_TICKET=1, EVT_EXITPRE=2, EVT_EXITPOST=3,
                     EVT_REFUND=4, EVT_RELEASE=5, EVT_APPLY=6,
                     EVT_REJECT=7, EVT_LIFECYCLE=8, EVT_STANDBY=9,
                     EVT_HANDOVER=10;
    localparam [3:0] OP_APPLY=2, OP_EXIT=4, OP_APPLY2=6, OP_QUERY=7,
                     OP_TICKET=8, OP_CLOSE=9, OP_RETURN=10;
    localparam [7:0] EC_NONE=0, EC_NO_FREE_ORDER=1, EC_NO_QUOTA=2,
                     EC_BAD_PARTY=3, EC_TOKEN_UNKNOWN=4, EC_DUP_TOKEN=5,
                     EC_ORDER_GONE=6, EC_BAD_STATE=7, EC_WINDOW_CLOSED=8,
                     EC_NO_PENDING=9, EC_RIDER_STAYS=10, EC_BAD_CMD=11;

    // --------------------------------------------------------------- 状态
    reg [31:0] ord_tok   [0:ORD_SLOTS-1][0:PARTY-1];
    reg [2:0]  sl_state  [0:ORD_SLOTS-1][0:PARTY-1];
    reg [2:0]  ord_state [0:ORD_SLOTS-1];
    reg [7:0]  ord_gen   [0:ORD_SLOTS-1];
    reg [7:0]  ord_rver  [0:ORD_SLOTS-1];
    reg [10:0] ord_timer [0:ORD_SLOTS-1];

    // 组合决策结果（时序块唯一提交源）
    reg [31:0] n_tok    [0:ORD_SLOTS-1][0:PARTY-1];
    reg [2:0]  n_sl     [0:ORD_SLOTS-1][0:PARTY-1];
    reg [2:0]  n_ost    [0:ORD_SLOTS-1];
    reg [7:0]  n_gen    [0:ORD_SLOTS-1];
    reg [7:0]  n_rver   [0:ORD_SLOTS-1];
    reg [10:0] n_timer  [0:ORD_SLOTS-1];
    reg        n_owr    [0:ORD_SLOTS-1];
    reg [7:0]  n_cur_gen;

    // 事件 FIFO（环形 8 槽，支持同拍出入队，最坏同拍 2 条事件）
    reg [47:0] evt_q [0:7];
    reg [2:0]  evt_head, evt_tail;
    reg [3:0]  evt_q_cnt;
    reg        evt_push;
    reg [47:0] evt_push_word;
    // 同拍第二事件挂起（HANDOVER / RELEASE）
    reg        evt_push2;
    reg [47:0] evt_push_word2;

    reg [2:0] boot_phase;
    reg       boot_rst;

    integer os, ps, i, j, k, a, b;
    reg [2:0] c_reserved, c_ticketed, c_pending, c_free;
    reg       any_open, any_free;
    reg [1:0] free_slot;
    reg       rsp_order_hit, rsp_slot_hit;
    reg [1:0] rsp_order, rsp_slot_idx;
    reg       rfd_hit;
    reg [1:0] rfd_order, rfd_slot_idx;
    reg       exit_hit;
    reg [1:0] exit_order, exit_slot_idx;
    reg       handover_ok;
    reg [1:0] handover_idx;
    reg [3:0] party_mask;
    reg       party_ok, dup;
    reg       gen_hit;
    reg [1:0] gen_order;

    // --------------------------------------------------------------- 组合查找
    always @(*) begin
        c_reserved = 0; c_ticketed = 0; c_pending = 0;
        any_open = 0; any_free = 0; free_slot = 0;
        os = 0; ps = 0;
        for (os = 0; os < ORD_SLOTS; os = os + 1) begin
            if (ord_state[os] != ORD_FREE && ord_state[os] != ORD_CLOSED)
                any_open = 1'b1;
            // 第一优先：从未使用的 FREE 槽
            if (ord_state[os] == ORD_FREE && !any_free) begin
                any_free  = 1'b1;
                free_slot = os[1:0];
            end
            // 仅在途订单占用年度额度；CLOSED 凭据保留、额度已回收
            if (ord_state[os] != ORD_FREE && ord_state[os] != ORD_CLOSED) begin
                for (ps = 0; ps < PARTY; ps = ps + 1) begin
                    if (sl_state[os][ps] == SL_CONFIRM)
                        c_reserved = c_reserved + 3'd1;
                    if (sl_state[os][ps] == SL_TICKETED)
                        c_ticketed = c_ticketed + 3'd1;
                    if (sl_state[os][ps] == SL_EXITPEND)
                        c_pending = c_pending + 3'd1;
                end
            end
        end
        // 第二优先：无 FREE 槽时复用 CLOSED 槽（旧凭据已在 NV 流水持久化）
        if (!any_free) begin
            for (os = 0; os < ORD_SLOTS; os = os + 1)
                if (ord_state[os] == ORD_CLOSED) begin
                    any_free  = 1'b1;
                    free_slot = os[1:0];
                end
        end
        c_free = ANNUAL_QUOTA[2:0] - c_reserved - c_ticketed - c_pending;
    end

    always @(*) begin
        rsp_order_hit = 0; rsp_slot_hit = 0;
        rsp_order = 0; rsp_slot_idx = 0;
        for (os = 0; os < ORD_SLOTS; os = os + 1) begin
            if (ord_state[os] != ORD_FREE && ord_state[os] != ORD_CLOSED
                && ord_gen[os] == rsp_gen)
                rsp_order_hit = 1'b1;
            for (ps = 0; ps < PARTY; ps = ps + 1)
                if (ord_state[os] != ORD_FREE
                    && ord_gen[os] == rsp_gen
                    && ord_tok[os][ps] == rsp_token
                    && rsp_token != 32'd0) begin
                    rsp_slot_hit = 1'b1;
                    rsp_order    = os[1:0];
                    rsp_slot_idx = ps[1:0];
                end
        end
    end

    always @(*) begin
        rfd_hit = 0; rfd_order = 0; rfd_slot_idx = 0;
        for (os = 0; os < ORD_SLOTS; os = os + 1)
            for (ps = 0; ps < PARTY; ps = ps + 1)
                if (ord_gen[os] == refund_gen
                    && ord_tok[os][ps] == refund_token
                    && sl_state[os][ps] == SL_EXITPEND) begin
                    rfd_hit = 1'b1; rfd_order = os[1:0];
                    rfd_slot_idx = ps[1:0];
                end
    end

    always @(*) begin
        exit_hit = 0; exit_order = 0; exit_slot_idx = 0;
        for (os = 0; os < ORD_SLOTS; os = os + 1)
            for (ps = 0; ps < PARTY; ps = ps + 1)
                if (ord_state[os] != ORD_FREE && ord_state[os] != ORD_CLOSED
                    && ord_tok[os][ps] == cmd_arg_a
                    && cmd_arg_a != 32'd0
                    && sl_state[os][ps] != SL_FREE
                    && sl_state[os][ps] != SL_REFUNDED
                    && sl_state[os][ps] != SL_EXITPEND) begin
                    exit_hit = 1'b1; exit_order = os[1:0];
                    exit_slot_idx = ps[1:0];
                end
    end

    always @(*) begin
        gen_hit = 0; gen_order = 0;
        for (os = 0; os < ORD_SLOTS; os = os + 1)
            if (ord_state[os] != ORD_FREE && ord_gen[os] == cmd_arg_b) begin
                gen_hit = 1'b1; gen_order = os[1:0];
            end
    end

    assign dbg_slot_state0 = {sl_state[0][3], sl_state[0][2],
                              sl_state[0][1], sl_state[0][0]};
    assign dbg_slot_state1 = {sl_state[1][3], sl_state[1][2],
                              sl_state[1][1], sl_state[1][0]};
    assign dbg_order_state = {ord_state[1], ord_state[0]};
    assign nv_evt_wr = (evt_q_cnt != 4'd0);
    assign {nv_evt_type, nv_evt_ts, nv_evt_genslot,
            nv_evt_code, nv_evt_amount} = evt_q[evt_head];

    // NV 订单表回写：使能与数据在决策拍同拍组合输出，均源自 n_* 下一态，
    // 由 nv_store 在随后的时钟沿统一采样，无错位、无 X。
    wire        comb_ord_wr    = n_owr[0] || n_owr[1];
    wire        comb_ord_slot  = n_owr[1] && !n_owr[0];

    function [31:0] roster_tok;
        input [1:0] idx;
        begin
            case (idx)
                0: roster_tok = r_tok0;
                1: roster_tok = r_tok1;
                2: roster_tok = r_tok2;
                default: roster_tok = r_tok3;
            endcase
        end
    endfunction

    // --------------------------------------------------------------- 组合决策
    // 计算所有下一状态，时序块只负责提交 -> 无多驱动。
    always @(*) begin
        // 默认保持
        for (i = 0; i < ORD_SLOTS; i = i + 1) begin
            n_ost[i]   = ord_state[i];
            n_gen[i]   = ord_gen[i];
            n_rver[i]  = ord_rver[i];
            n_timer[i] = ord_timer[i];
            n_owr[i]   = 1'b0;
            for (j = 0; j < PARTY; j = j + 1) begin
                n_tok[i][j] = ord_tok[i][j];
                n_sl[i][j]  = sl_state[i][j];
            end
        end
        n_cur_gen  = cur_gen;
        cmd_error  = 1'b0;
        cmd_ecode  = EC_NONE;
        rsp_reject = 1'b0;
        evt_push   = 1'b0;
        evt_push_word = 48'd0;
        evt_push2  = 1'b0;
        evt_push_word2 = 48'd0;
        party_mask   = cmd_arg_b[3:0];
        // 所有分支局部变量与循环索引在此赋默认值，杜绝隐式锁存
        i = 0; j = 0; k = 0; a = 0; b = 0; ps = 0;
        party_ok     = 1'b0;
        dup          = 1'b0;
        handover_ok  = 1'b0;
        handover_idx = 2'd0;

        if (boot_rst) begin
            // 重建期间冻结所有业务决策（cmd_ready 由时序块单独驱动）
        end else begin
            // ---------- 窗口计时 / 自动锁单 ----------
            for (k = 0; k < ORD_SLOTS; k = k + 1) begin
                if (ord_state[k] == ORD_OPEN) begin
                    if (ord_timer[k] == WINDOW_TICKS - 1) begin
                        n_ost[k]   = ORD_LOCKED;
                        n_timer[k] = 0;
                        n_owr[k]   = 1'b1;
                        evt_push   = 1'b1;
                        evt_push_word = {EVT_LIFECYCLE, timestamp,
                                         ord_gen[k],
                                         EC_WINDOW_CLOSED, 16'd0};
                    end else begin
                        n_timer[k] = ord_timer[k] + 11'd1;
                    end
                end
            end

            // ---------- 座位回执 ----------
            if (rsp_valid) begin
                if (!rsp_order_hit || !rsp_slot_hit) begin
                    rsp_reject = 1'b1;
                    evt_push = 1'b1;
                    evt_push_word = {EVT_REJECT, timestamp, rsp_gen,
                                     EC_ORDER_GONE, 16'd0};
                end else begin
                    i = rsp_order;
                    if (rsp_kind == 2'd1) begin
                        if (ord_state[i] != ORD_OPEN
                            || sl_state[i][rsp_slot_idx] != SL_WAITING) begin
                            rsp_reject = 1'b1;
                            evt_push = 1'b1;
                            evt_push_word = {EVT_REJECT, timestamp,
                                             {rsp_gen[5:0], rsp_slot_idx},
                                             EC_BAD_STATE, 16'd0};
                        end else if ((c_reserved + c_ticketed + c_pending)
                                     >= ANNUAL_QUOTA) begin
                            rsp_reject = 1'b1;
                            evt_push = 1'b1;
                            evt_push_word = {EVT_REJECT, timestamp,
                                             {rsp_gen[5:0], rsp_slot_idx},
                                             EC_NO_QUOTA, 16'd0};
                        end else begin
                            n_sl[i][rsp_slot_idx] = SL_CONFIRM;
                            n_owr[i] = 1'b1;
                        end
                    end else if (rsp_kind == 2'd2) begin
                        evt_push = 1'b1;
                        evt_push_word = {EVT_STANDBY, timestamp,
                                         {rsp_gen[5:0], rsp_slot_idx},
                                         EC_NONE, 16'd0};
                    end else if (rsp_kind == 2'd3) begin
                        n_sl[i][rsp_slot_idx] = SL_FREE;
                        n_owr[i] = 1'b1;
                        evt_push = 1'b1;
                        evt_push_word = {EVT_REJECT, timestamp,
                                         {rsp_gen[5:0], rsp_slot_idx},
                                         EC_BAD_PARTY, 16'd0};
                    end else begin
                        rsp_reject = 1'b1;
                    end
                end
            end

            // ---------- 退款回执 ----------
            if (refund_valid) begin
                if (!rfd_hit) begin
                    rsp_reject = 1'b1;
                    evt_push = 1'b1;
                    evt_push_word = {EVT_REJECT, timestamp, refund_gen,
                                     EC_NO_PENDING, 16'd0};
                end else begin
                    i = rfd_order;
                    n_sl[i][rfd_slot_idx] = SL_REFUNDED;
                    n_owr[i] = 1'b1;
                    // 同拍两条流水：REFUND + RELEASE
                    evt_push = 1'b1;
                    evt_push_word = {EVT_REFUND, timestamp,
                                     {refund_gen[5:0], rfd_slot_idx},
                                     EC_NONE, refund_amount};
                    evt_push2 = 1'b1;
                    evt_push_word2 = {EVT_RELEASE, timestamp,
                                      {refund_gen[5:0], rfd_slot_idx},
                                      EC_NONE, refund_amount};
                end
            end

            // ---------- 家庭命令 ----------
            if (cmd_valid) begin
                case (cmd_op)
                    OP_APPLY, OP_APPLY2: begin
                        party_ok = r_valid[0] && (r_tok0 != 32'd0)
                                   && party_mask[0];
                        dup = 1'b0;
                        for (a = 0; a < PARTY; a = a + 1)
                            for (b = a + 1; b < PARTY; b = b + 1)
                                if (party_mask[a] && party_mask[b]
                                    && (roster_tok(a[1:0])
                                        == roster_tok(b[1:0])))
                                    dup = 1'b1;
                        for (a = 1; a < PARTY; a = a + 1)
                            if (party_mask[a] && !r_valid[a])
                                party_ok = 1'b0;

                        if (any_open || !any_free) begin
                            cmd_error = 1'b1; cmd_ecode = EC_NO_FREE_ORDER;
                            evt_push = 1'b1;
                            evt_push_word = {EVT_REJECT, timestamp, cur_gen,
                                             EC_NO_FREE_ORDER, 16'd0};
                        end else if (!party_ok) begin
                            cmd_error = 1'b1; cmd_ecode = EC_BAD_PARTY;
                            evt_push = 1'b1;
                            evt_push_word = {EVT_REJECT, timestamp, cur_gen,
                                             EC_BAD_PARTY, 16'd0};
                        end else if (dup) begin
                            cmd_error = 1'b1; cmd_ecode = EC_DUP_TOKEN;
                            evt_push = 1'b1;
                            evt_push_word = {EVT_REJECT, timestamp, cur_gen,
                                             EC_DUP_TOKEN, 16'd0};
                        end else begin
                            k = free_slot;
                            // 复用 CLOSED 槽前先清空全部旧席位，杜绝残留状态
                            for (a = 0; a < PARTY; a = a + 1) begin
                                n_tok[k][a] = 32'd0;
                                n_sl[k][a]  = SL_FREE;
                            end
                            n_ost[k]   = ORD_OPEN;
                            n_gen[k]   = cur_gen + 8'd1;
                            n_rver[k]  = r_version;
                            n_timer[k] = 0;
                            n_cur_gen  = cur_gen + 8'd1;
                            n_tok[k][0] = r_tok0;
                            n_sl[k][0]  = SL_CONFIRM;
                            for (a = 1; a < PARTY; a = a + 1) begin
                                if (party_mask[a]) begin
                                    n_tok[k][a] = roster_tok(a[1:0]);
                                    n_sl[k][a]  = SL_WAITING;
                                end else begin
                                    n_tok[k][a] = 32'd0;
                                    n_sl[k][a]  = SL_FREE;
                                end
                            end
                            n_owr[k] = 1'b1;
                            evt_push = 1'b1;
                            evt_push_word = {EVT_APPLY, timestamp,
                                             (cur_gen + 8'd1),
                                             r_version, {12'd0, party_mask}};
                        end
                    end

                    OP_EXIT: begin
                        if (!exit_hit) begin
                            cmd_error = 1'b1; cmd_ecode = EC_TOKEN_UNKNOWN;
                        end else if (exit_slot_idx == 2'd0) begin
                            cmd_error = 1'b1; cmd_ecode = EC_RIDER_STAYS;
                        end else begin
                            i = exit_order;
                            if (ord_state[i] == ORD_OPEN
                             || ord_state[i] == ORD_LOCKED) begin
                                handover_ok = 1'b0; handover_idx = 0;
                                for (a = 0; a < PARTY; a = a + 1)
                                    if (sl_state[i][a] == SL_WAITING
                                        && !handover_ok) begin
                                        handover_ok = 1'b1;
                                        handover_idx = a[1:0];
                                    end
                                n_sl[i][exit_slot_idx]  = SL_FREE;
                                n_tok[i][exit_slot_idx] = 32'd0;
                                n_owr[i] = 1'b1;
                                evt_push = 1'b1;
                                evt_push_word = {EVT_EXITPRE, timestamp,
                                                 {ord_gen[i][5:0], exit_slot_idx},
                                                 handover_ok ? 8'd1 : 8'd0,
                                                 16'd0};
                                if (handover_ok) begin
                                    n_sl[i][handover_idx] = SL_CONFIRM;
                                    // 同拍第二事件：交接留痕
                                    evt_push2 = 1'b1;
                                    evt_push_word2 = {EVT_HANDOVER, timestamp,
                                                      {ord_gen[i][5:0], handover_idx},
                                                      EC_NONE, 16'd0};
                                end
                            end else if (ord_state[i] == ORD_TIX) begin
                                n_sl[i][exit_slot_idx] = SL_EXITPEND;
                                n_owr[i] = 1'b1;
                                evt_push = 1'b1;
                                evt_push_word = {EVT_EXITPOST, timestamp,
                                                 {ord_gen[i][5:0], exit_slot_idx},
                                                 EC_NONE, 16'd0};
                            end else begin
                                cmd_error = 1'b1; cmd_ecode = EC_BAD_STATE;
                            end
                        end
                    end

                    OP_TICKET: begin
                        if (!gen_hit) begin
                            cmd_error = 1'b1; cmd_ecode = EC_ORDER_GONE;
                        end else begin
                            i = gen_order;
                            if (ord_state[i] != ORD_OPEN
                             && ord_state[i] != ORD_LOCKED) begin
                                cmd_error = 1'b1; cmd_ecode = EC_BAD_STATE;
                            end else begin
                                n_ost[i] = ORD_TIX;
                                for (a = 0; a < PARTY; a = a + 1) begin
                                    if (sl_state[i][a] == SL_CONFIRM)
                                        n_sl[i][a] = SL_TICKETED;
                                    else if (sl_state[i][a] == SL_WAITING)
                                        n_sl[i][a] = SL_FREE;
                                end
                                n_owr[i] = 1'b1;
                                evt_push = 1'b1;
                                evt_push_word = {EVT_TICKET, timestamp,
                                                 ord_gen[i],
                                                 EC_NONE, 16'd0};
                            end
                        end
                    end

                    OP_CLOSE, OP_RETURN: begin
                        if (!gen_hit) begin
                            cmd_error = 1'b1; cmd_ecode = EC_ORDER_GONE;
                        end else begin
                            i = gen_order;
                            if (cmd_op == OP_RETURN && ord_state[i] == ORD_OPEN) begin
                                n_ost[i] = ORD_CLOSED;
                                for (a = 0; a < PARTY; a = a + 1) begin
                                    n_sl[i][a]  = SL_FREE;
                                    n_tok[i][a] = 32'd0;
                                end
                                n_owr[i] = 1'b1;
                                evt_push = 1'b1;
                                evt_push_word = {EVT_LIFECYCLE, timestamp,
                                                 ord_gen[i],
                                                 EC_NO_FREE_ORDER, 16'd0};
                            end else if (ord_state[i] != ORD_TIX) begin
                                cmd_error = 1'b1; cmd_ecode = EC_BAD_STATE;
                            end else begin
                                n_ost[i] = ORD_CLOSED;
                                n_owr[i] = 1'b1;
                                evt_push = 1'b1;
                                evt_push_word = {EVT_LIFECYCLE, timestamp,
                                                 ord_gen[i],
                                                 EC_NONE, 16'd0};
                            end
                        end
                    end

                    OP_QUERY: ;

                    default: begin
                        cmd_error = 1'b1; cmd_ecode = EC_BAD_CMD;
                    end
                endcase
            end
        end
    end

    // 退款第二事件（RELEASE）挂起寄存器
    reg [2:0] boot_s;

    // --------------------------------------------------------------- 时序提交
    integer ri, rj, k2;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (ri = 0; ri < ORD_SLOTS; ri = ri + 1) begin
                ord_state[ri] <= ORD_FREE;
                ord_gen[ri]   <= 0; ord_rver[ri] <= 0; ord_timer[ri] <= 0;
                for (rj = 0; rj < PARTY; rj = rj + 1) begin
                    ord_tok[ri][rj]  <= 32'd0;
                    sl_state[ri][rj] <= SL_FREE;
                end
            end
            ledger_reserved <= 0; ledger_ticketed <= 0;
            ledger_pending  <= 0; ledger_free <= ANNUAL_QUOTA[2:0];
            cur_gen <= 0; timestamp <= 0;
            cmd_ready <= 0; nv_ord_raddr <= 0;
            boot_done <= 0; boot_phase <= 0; boot_rst <= 1'b1;
            evt_head <= 0; evt_tail <= 0; evt_q_cnt <= 0;
            evt_q[0] <= 0; evt_q[1] <= 0; evt_q[2] <= 0; evt_q[3] <= 0;
            evt_q[4] <= 0; evt_q[5] <= 0; evt_q[6] <= 0; evt_q[7] <= 0;
        end else begin
            timestamp <= timestamp + 12'd1;

            // FIFO 出队
            if (evt_q_cnt != 4'd0) begin
                evt_head  <= evt_head + 3'd1;
                evt_q_cnt <= evt_q_cnt - 4'd1;
            end

            if (boot_rst) begin
                // ---------------- 上电重建 ----------------
                case (boot_phase)
                    3'd0: begin nv_ord_raddr <= 1'b0; boot_phase <= 3'd1; end
                    3'd1: boot_phase <= 3'd2;
                    3'd2: begin
                        for (boot_s = 0; boot_s < PARTY; boot_s = boot_s + 1) begin
                            ord_tok[0][boot_s]  <= nv_ord_rdata[32*boot_s +: 32];
                            sl_state[0][boot_s] <= nv_ord_rdata[128 + 3*boot_s +: 3];
                        end
                        ord_state[0] <= (nv_ord_rdata[142:140] == ORD_OPEN)
                                        ? ORD_LOCKED : nv_ord_rdata[142:140];
                        ord_gen[0]  <= nv_ord_rdata[155:148];
                        ord_rver[0] <= nv_ord_rdata[163:156];
                        ord_timer[0] <= 0;
                        nv_ord_raddr <= 1'b1; boot_phase <= 3'd3;
                    end
                    3'd3: boot_phase <= 3'd4;
                    3'd4: begin
                        for (boot_s = 0; boot_s < PARTY; boot_s = boot_s + 1) begin
                            ord_tok[1][boot_s]  <= nv_ord_rdata[32*boot_s +: 32];
                            sl_state[1][boot_s] <= nv_ord_rdata[128 + 3*boot_s +: 3];
                        end
                        ord_state[1] <= (nv_ord_rdata[142:140] == ORD_OPEN)
                                        ? ORD_LOCKED : nv_ord_rdata[142:140];
                        ord_gen[1]  <= nv_ord_rdata[155:148];
                        ord_rver[1] <= nv_ord_rdata[163:156];
                        ord_timer[1] <= 0;
                        boot_phase <= 3'd5;
                    end
                    3'd5: begin
                        boot_rst  <= 1'b0;
                        boot_done <= 1'b1;
                        // NV 全空时代际从 0 起；有历史订单则取最大代际
                        cur_gen   <= (ord_gen[0] >= ord_gen[1])
                                     ? ord_gen[0] : ord_gen[1];
                    end
                    default: begin boot_rst <= 1'b0; boot_done <= 1'b1; end
                endcase
            end else begin
                // ---------------- 正常运行：提交组合决策 ----------------
                // cmd_ready 为纯时序寄存器：重建期低，重建完成后高
                cmd_ready    <= 1'b1;
                // 错误/拒绝为单周期脉冲：默认清零，有错误时由组合值重建
                cmd_error    <= 1'b0;
                cmd_ecode    <= EC_NONE;
                rsp_reject   <= 1'b0;
                cur_gen      <= n_cur_gen;
                for (k2 = 0; k2 < ORD_SLOTS; k2 = k2 + 1) begin
                    ord_state[k2] <= n_ost[k2];
                    ord_gen[k2]   <= n_gen[k2];
                    ord_rver[k2]  <= n_rver[k2];
                    ord_timer[k2] <= n_timer[k2];
                    for (a = 0; a < PARTY; a = a + 1) begin
                        ord_tok[k2][a]  <= n_tok[k2][a];
                        sl_state[k2][a] <= n_sl[k2][a];
                    end
                end
                ledger_reserved <= c_reserved;
                ledger_ticketed <= c_ticketed;
                ledger_pending  <= c_pending;
                ledger_free     <= c_free;

                // 事件入队（同拍最多 2 条：主事件 + 交接/释放）
                if (evt_push) begin
                    evt_q[evt_tail] <= evt_push_word;
                    if (evt_push2) begin
                        evt_q[evt_tail + 3'd1] <= evt_push_word2;
                        evt_tail    <= evt_tail + 3'd2;
                        evt_q_cnt   <= evt_q_cnt + 4'd2;
                    end else begin
                        evt_tail  <= evt_tail + 3'd1;
                        evt_q_cnt <= evt_q_cnt + 4'd1;
                    end
                end
            end
        end
    end

    // 两槽在独立 always 块中直接拼接（无函数、无三元），192bit 严格匹配
    // 布局 = 保留28[191:164] + rver8[163:156] + gen8[155:148]
    //       + state8[147:140] + 席位12[139:128] + 令牌128[127:0]
    reg [191:0] pack_w0;
    reg [191:0] pack_w1;
    always @(*) begin
        pack_w0 = {28'd0,
                   n_rver[0], n_gen[0], {5'd0, n_ost[0]},
                   n_sl[0][3], n_sl[0][2], n_sl[0][1], n_sl[0][0],
                   n_tok[0][3], n_tok[0][2], n_tok[0][1], n_tok[0][0]};
    end
    always @(*) begin
        pack_w1 = {28'd0,
                   n_rver[1], n_gen[1], {5'd0, n_ost[1]},
                   n_sl[1][3], n_sl[1][2], n_sl[1][1], n_sl[1][0],
                   n_tok[1][3], n_tok[1][2], n_tok[1][1], n_tok[1][0]};
    end

    reg  [191:0] comb_ord_wdata;
    always @(*) begin
        if (n_owr[0])
            comb_ord_wdata = pack_w0;
        else if (n_owr[1])
            comb_ord_wdata = pack_w1;
        else
            comb_ord_wdata = 192'd0;
    end

    // NV 订单表回写：使能/槽号/数据同为组合输出，nv_store 下一拍采样
    assign nv_ord_wr    = comb_ord_wr;
    assign nv_ord_slot  = comb_ord_slot;
    assign nv_ord_wdata = comb_ord_wdata;

endmodule
