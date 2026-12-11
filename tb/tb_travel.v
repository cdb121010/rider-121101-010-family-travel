// ============================================================================
// tb_travel : travel_benefit_top 自校验测试台（双时钟域）。
//
// 覆盖场景
//   A. 名单建立与版本化（骑手 + 3 家属，重复令牌/移除）
//   B. 订单申请、两批次确认、候补不占权益
//   C. 出票前退出 -> 等候家属接手
//   D. 出票后退出 -> 凭据保留 -> 退款回执 -> 余额释放
//   E. 第二订单抢先到达被拒；完结/退回后新申请受理
//   F. 窗口到期自动锁单
//   G. 年度 4 席位超发拦截
//   H. 名单更新不影响已出票订单（快照），新申请使用新关系
//   I. 跨时钟交错（服务商域不同频率）
// 失败立即 $finish_and_return(1)；全程 VCD 记录座位/退款/权益。
// ============================================================================
`timescale 1ns/1ps
module tb_travel;

    // ------------------------------------------------------------ 时钟/复位
    reg clk = 0;          // 家庭控制域 100MHz
    reg p_clk = 0;        // 服务商域 ~66MHz
    reg rst_n = 0;
    reg por_n = 0;
    always #5  clk   = ~clk;
    always #7  p_clk  = ~p_clk;

    // ------------------------------------------------------------ DUT 信号
    reg         roster_valid = 0;
    reg  [1:0]  roster_slot = 0;
    reg         roster_remove = 0;
    reg  [31:0] roster_token = 0;

    reg         cmd_valid = 0;
    wire        cmd_ready;
    reg  [3:0]  cmd_op = 0;
    reg  [31:0] cmd_arg_a = 0;
    reg  [7:0]  cmd_arg_b = 0;
    wire        cmd_error;
    wire [7:0]  cmd_ecode;

    reg         p_seat_valid = 0;
    wire        p_seat_ready;
    reg  [41:0] p_seat_packet = 0;
    reg         p_refund_valid = 0;
    wire        p_refund_ready;
    reg  [41:0] p_refund_packet = 0;
    reg  [15:0] p_refund_amount = 0;

    reg  [4:0]  nv_evt_addr = 0;
    wire [47:0] nv_evt_rdata;
    wire [4:0]  nv_evt_wptr;
    wire [5:0]  nv_evt_count;

    wire        boot_done;
    wire [2:0]  ledger_reserved, ledger_ticketed, ledger_pending, ledger_free;
    wire [7:0]  cur_gen;
    wire [11:0] timestamp;
    wire [11:0] dbg_slot_state0, dbg_slot_state1;
    wire [5:0]  dbg_order_state;
    wire [7:0]  roster_version;
    wire [3:0]  roster_slots_valid;

    integer errors = 0;
    integer checks = 0;
    integer dbgi;
    reg [7:0] gen1, gen2;

    // 命令窗口内锁存错误脉冲（与具体拍数解耦，稳健捕获单周期脉冲）
    reg       mon_arm = 0;
    reg       mon_err = 0;
    reg [7:0] mon_ec  = 0;
    always @(posedge clk) begin
        if (mon_arm && cmd_error) begin
            mon_err <= 1'b1;
            mon_ec  <= cmd_ecode;
        end
    end

    // 席位状态编码（与 RTL 一致）
    localparam [2:0] SL_FREE=0, SL_WAITING=1, SL_CONFIRM=2,
                     SL_TICKETED=3, SL_EXITPEND=4, SL_REFUNDED=5;
    localparam [2:0] ORD_FREE=0, ORD_OPEN=1, ORD_LOCKED=2,
                     ORD_TIX=3, ORD_CLOSED=4;

    travel_benefit_top #(.WINDOW_TICKS(64)) dut (
        .clk(clk), .rst_n(rst_n), .por_n(por_n),
        .roster_valid(roster_valid), .roster_slot(roster_slot),
        .roster_remove(roster_remove), .roster_token(roster_token),
        .cmd_valid(cmd_valid), .cmd_ready(cmd_ready),
        .cmd_op(cmd_op), .cmd_arg_a(cmd_arg_a), .cmd_arg_b(cmd_arg_b),
        .cmd_error(cmd_error), .cmd_ecode(cmd_ecode),
        .p_clk(p_clk), .p_rst_n(rst_n),
        .p_seat_valid(p_seat_valid), .p_seat_ready(p_seat_ready),
        .p_seat_packet(p_seat_packet),
        .p_refund_valid(p_refund_valid), .p_refund_ready(p_refund_ready),
        .p_refund_packet(p_refund_packet), .p_refund_amount(p_refund_amount),
        .nv_evt_addr(nv_evt_addr), .nv_evt_rdata(nv_evt_rdata),
        .nv_evt_wptr(nv_evt_wptr), .nv_evt_count(nv_evt_count),
        .boot_done(boot_done),
        .ledger_reserved(ledger_reserved), .ledger_ticketed(ledger_ticketed),
        .ledger_pending(ledger_pending), .ledger_free(ledger_free),
        .cur_gen(cur_gen), .timestamp(timestamp),
        .dbg_slot_state0(dbg_slot_state0), .dbg_slot_state1(dbg_slot_state1),
        .dbg_order_state(dbg_order_state),
        .roster_version(roster_version),
        .roster_slots_valid(roster_slots_valid)
    );

    // ------------------------------------------------------------ 任务
    task check;
        input [127:0] name;
        input         cond;
        begin
            checks = checks + 1;
            if (!cond) begin
                errors = errors + 1;
                $display("FAIL [%0s] t=%0t gen=%0d free=%0d res=%0d tix=%0d pend=%0d",
                         name, $time, cur_gen, ledger_free,
                         ledger_reserved, ledger_ticketed, ledger_pending);
            end else begin
                $display("ok   [%0s] t=%0t", name, $time);
            end
        end
    endtask

    task roster_upd;
        input [1:0]  slot;
        input        remove;
        input [31:0] token;
        begin
            @(negedge clk);
            roster_valid  <= 1'b1;
            roster_slot   <= slot;
            roster_remove <= remove;
            roster_token  <= token;
            @(negedge clk);
            roster_valid  <= 1'b0;
            roster_remove <= 1'b0;
        end
    endtask

    task do_cmd;
        input [3:0]  op;
        input [31:0] a;
        input [7:0]  b;
        input        expect_err;
        input [7:0]  expect_ec;
        begin
            @(negedge clk);
            while (!cmd_ready) @(negedge clk);
            mon_err = 1'b0; mon_ec = 8'd0; mon_arm = 1'b1;
            cmd_valid <= 1'b1; cmd_op <= op; cmd_arg_a <= a; cmd_arg_b <= b;
            @(negedge clk);
            cmd_valid <= 1'b0;
            repeat (3) @(negedge clk);   // 等待提交与单周期错误脉冲出现
            mon_arm = 1'b0;
            check("cmd-error", mon_err === expect_err);
            if (expect_err)
                check("cmd-ecode", mon_ec === expect_ec);
        end
    endtask

    // 服务商域发包（4 相握手，异步于家庭域）
    task seat_rsp;
        input [1:0]  kind;
        input [31:0] token;
        input [7:0]  gen;
        begin
            @(negedge p_clk);
            p_seat_packet <= {token, kind, gen};
            p_seat_valid  <= 1'b1;
            @(negedge p_clk);
            while (!p_seat_ready) @(negedge p_clk);
            @(negedge p_clk);
            p_seat_valid <= 1'b0;
            // 等待 CDC 穿越到家庭域并被消化
            repeat (7) @(negedge clk);
        end
    endtask

    task refund_rsp;
        input [31:0] token;
        input [7:0]  gen;
        input [15:0] amount;
        begin
            @(negedge p_clk);
            p_refund_packet <= {token, 2'h2, gen};
            p_refund_amount <= amount;
            p_refund_valid  <= 1'b1;
            @(negedge p_clk);
            while (!p_refund_ready) @(negedge p_clk);
            @(negedge p_clk);
            p_refund_valid <= 1'b0;
            repeat (10) @(negedge clk);  // 两条流水（退款+释放）排空
        end
    endtask

    function [2:0] slot0;
        input [1:0] idx;
        begin
            case (idx)
                0: slot0 = dbg_slot_state0[2:0];
                1: slot0 = dbg_slot_state0[5:3];
                2: slot0 = dbg_slot_state0[8:6];
                default: slot0 = dbg_slot_state0[11:9];
            endcase
        end
    endfunction
    function [2:0] slot1;
        input [1:0] idx;
        begin
            case (idx)
                0: slot1 = dbg_slot_state1[2:0];
                1: slot1 = dbg_slot_state1[5:3];
                2: slot1 = dbg_slot_state1[8:6];
                default: slot1 = dbg_slot_state1[11:9];
            endcase
        end
    endfunction

    // ------------------------------------------------------------ 主序列
    initial begin
        $dumpfile("build/travel.vcd");
        $dumpvars(0, tb_travel);

        // -------- 上电 --------
        por_n = 0; rst_n = 0;
        repeat (4) @(posedge clk);
        por_n = 1;
        repeat (2) @(posedge clk);
        rst_n = 1;
        repeat (8) @(posedge clk);
        check("boot", boot_done === 1'b1);
        check("quota-init", ledger_free === 3'd4);

        // -------- A. 建立名单：骑手 R=0x100，家属 A/B/C --------
        roster_upd(2'd0, 1'b0, 32'h00000100);
        roster_upd(2'd1, 1'b0, 32'h00000201);
        roster_upd(2'd2, 1'b0, 32'h00000202);
        roster_upd(2'd3, 1'b0, 32'h00000203);
        check("roster-4", roster_slots_valid === 4'b1111);
        check("roster-ver", roster_version === 8'd4);

        // 重复令牌更新槽 3 -> D（新关系，版本继续累加）
        roster_upd(2'd3, 1'b0, 32'h00000204);
        check("roster-ver5", roster_version === 8'd5);

        // -------- B. 申请订单 1：全员 4 人，mask=0b1111 --------
        do_cmd(4'd2, 32'd0, 8'h0F, 1'b0, 8'd0);
        gen1 = cur_gen;
        check("gen1", gen1 === 8'd1);
        check("order1-open", dbg_order_state[2:0] === ORD_OPEN);
        check("rider-confirm", slot0(0) === SL_CONFIRM);
        check("fam-waiting", slot0(1) === SL_WAITING &&
                              slot0(2) === SL_WAITING &&
                              slot0(3) === SL_WAITING);
        check("reserve-1", ledger_reserved === 3'd1);
        check("free-3", ledger_free === 3'd3);

        // 第二订单抢先到达 -> 拒绝（在途）
        do_cmd(4'd6, 32'd0, 8'h0F, 1'b1, 8'd1);
        check("still-1-order", dbg_order_state[5:3] === ORD_FREE);

        // -------- 第一批确认：A、B（跨 p_clk），C 候补 --------
        seat_rsp(2'd1, 32'h00000201, gen1);
        check("A-confirm", slot0(1) === SL_CONFIRM);
        check("reserve-2", ledger_reserved === 3'd2);
        seat_rsp(2'd1, 32'h00000202, gen1);
        check("B-confirm", slot0(2) === SL_CONFIRM);
        check("reserve-3", ledger_reserved === 3'd3);
        seat_rsp(2'd2, 32'h00000204, gen1);   // 候补
        check("standby-not-ticket", slot0(3) === SL_WAITING);
        check("standby-no-quota", ledger_reserved === 3'd3);

        // 未知代际/令牌的回执 -> 业务拒绝
        seat_rsp(2'd1, 32'hDEADBEEF, gen1);
        seat_rsp(2'd1, 32'h00000201, 8'h7F);
        check("reject-no-corrupt", ledger_reserved === 3'd3);

        // -------- C. 出票前 B 退出 -> C（仍 WAITING）接手 --------
        do_cmd(4'd4, 32'h00000202, 8'd0, 1'b0, 8'd0);
        check("B-exit-free", slot0(2) === SL_FREE);
        check("C-handover", slot0(3) === SL_CONFIRM);
        check("reserve-still-3", ledger_reserved === 3'd3);

        // -------- 第二批确认：把 B 重新加回同单已无槽（B 槽 FREE 但
        //          令牌已清），确认 A 重复回执被状态机拒绝 --------
        seat_rsp(2'd1, 32'h00000201, gen1);   // 已 CONFIRM -> 拒绝
        check("dup-confirm-rejected", ledger_reserved === 3'd3);

        // -------- D. 出票 --------
        do_cmd(4'd8, 32'd0, gen1, 1'b0, 8'd0);
        check("order1-tix", dbg_order_state[2:0] === ORD_TIX);
        check("3-ticketed", ledger_ticketed === 3'd3);
        check("free-1", ledger_free === 3'd1);

        // 名单更新：移除 A、新增 E —— 不得影响已出票订单（快照）
        roster_upd(2'd1, 1'b1, 32'd0);
        roster_upd(2'd1, 1'b0, 32'h00000305);
        check("snapshot-intact", slot0(1) === SL_TICKETED);
        check("roster-ver7", roster_version === 8'd7);

        // -------- E. 出票后 A 退出：凭据保留，待退款不释放 --------
        do_cmd(4'd4, 32'h00000201, 8'd0, 1'b0, 8'd0);
        check("A-exitpend", slot0(1) === SL_EXITPEND);
        check("pending-1", ledger_pending === 3'd1);
        check("free-still-1", ledger_free === 3'd1);

        // 无对应待退款席位的退款回执 -> 拒绝
        refund_rsp(32'h00000202, gen1, 16'h1234);
        check("bad-refund-rejected", ledger_pending === 3'd1);

        // 正确退款回执 -> 退款 + 余额释放两条流水
        refund_rsp(32'h00000201, gen1, 16'h0ABC);
        check("A-refunded", slot0(1) === SL_REFUNDED);
        check("pending-clear", ledger_pending === 3'd0);
        check("free-back-2", ledger_free === 3'd2);
        check("tix-2", ledger_ticketed === 3'd2);

        // -------- F. 关闭订单 1，名额全释放 --------
        do_cmd(4'd9, 32'd0, gen1, 1'b0, 8'd0);
        check("order1-closed", dbg_order_state[2:0] === ORD_CLOSED);
        check("quota-full-again", ledger_free === 3'd4);

        // -------- G. 新申请使用更新后的关系（骑手+E+B槽空闲+D） --------
        do_cmd(4'd2, 32'd0, 8'h0B, 1'b0, 8'd0);  // mask 1011: 0,1,3
        gen2 = cur_gen;
        check("gen2", gen2 === 8'd2);
        check("order2-open", dbg_order_state[5:3] === ORD_OPEN);
        check("order1-record-kept", dbg_order_state[2:0] === ORD_CLOSED);

        // 骑手退出被拒
        do_cmd(4'd4, 32'h00000100, 8'd0, 1'b1, 8'd10);

        // 窗口到期自动锁单（WINDOW=64 拍，期间不确认任何家属）
        repeat (70) @(posedge clk);
        check("order2-locked", dbg_order_state[5:3] === ORD_LOCKED);
        // 锁单后到达的确认无效：槽位保持 WAITING，账本不增长
        seat_rsp(2'd1, 32'h00000204, gen2);
        check("late-confirm-rejected", slot1(3) === SL_WAITING);
        check("late-no-quota", ledger_reserved === 3'd1);

        // 锁单仍可出票（只有骑手）
        do_cmd(4'd8, 32'd0, gen2, 1'b0, 8'd0);
        check("order2-tix", dbg_order_state[5:3] === ORD_TIX);
        check("one-ticket", ledger_ticketed === 3'd1);
        do_cmd(4'd9, 32'd0, gen2, 1'b0, 8'd0);
        check("order2-closed", dbg_order_state[5:3] === ORD_CLOSED);
        check("quota-reset", ledger_free === 3'd4);

        // -------- H. 超发拦截：当前名单 3 个有效席位，全确认占满额度 --------
        // 两槽均 CLOSED，新单复用最低号 CLOSED 槽（NV 流水保留全部旧凭据）
        do_cmd(4'd2, 32'd0, 8'h07, 1'b0, 8'd0);  // mask 0111: 骑手+E+D
        gen1 = cur_gen;
        check("H-order-open", dbg_order_state[5:3] === ORD_OPEN);
        check("H-rider-confirm", slot1(0) === SL_CONFIRM);
        seat_rsp(2'd1, 32'h00000305, gen1);   // E 在槽1
        check("H-E-confirm", slot1(1) === SL_CONFIRM);
        seat_rsp(2'd1, 32'h00000202, gen1);   // 名单槽2当前为 B(0x202)
        check("quota-full", ledger_free === 3'd1 &&
              ledger_reserved === 3'd3);
        // 候补回执不得占用任何权益
        seat_rsp(2'd2, 32'h00000305, gen1);
        check("no-overissue", ledger_reserved === 3'd3 &&
              ledger_free === 3'd1);
        do_cmd(4'd10, 32'd0, gen1, 1'b0, 8'd0);   // 明确退回
        check("quota-returned", ledger_free === 3'd4);
        // -------- I. NV 流水非空，旧票可查 --------
        check("evt-log-has-records", nv_evt_count >= 6'd10);
        nv_evt_addr = nv_evt_wptr - 5'd1;
        @(posedge clk);
        $display("NV last event type=%0d ts=%0d",
                 nv_evt_rdata[47:44], nv_evt_rdata[43:32]);

        $display("---- checks=%0d errors=%0d ----", checks, errors);
        if (errors != 0) $finish_and_return(1);
        $finish;
    end

    // 运行期守护：年度额度永不为负、占用永不超发
    always @(posedge clk) begin
        if (boot_done) begin
            if ((ledger_reserved + ledger_ticketed + ledger_pending) > 3'd4) begin
                $display("FATAL over-issue t=%0t", $time);
                $finish_and_return(2);
            end
            if (ledger_free > 3'd4) begin
                $display("FATAL free quota corrupt t=%0t", $time);
                $finish_and_return(2);
            end
        end
    end

endmodule
