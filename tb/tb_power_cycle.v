// ============================================================================
// tb_power_cycle : 断电/上电恢复测试。
//
// 流程：建立名单 -> 申请 -> 分批确认 -> 出票 -> 一位家属退出待退款 ->
//       部分退款 -> 断电（仅功能复位，por_n 保持，模拟备份电源域不掉电）->
//       重建后分别核对：出票席位、退出待退款席位、已释放余额、新申请受理。
// 同时核对 NV 事件流水里 TICKET / EXITPOST / REFUND / RELEASE 四类记录齐全。
// ============================================================================
`timescale 1ns/1ps
module tb_power_cycle;

    reg clk = 0, p_clk = 0, rst_n = 0, por_n = 0;
    always #5 clk  = ~clk;
    always #7 p_clk = ~p_clk;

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
    wire [11:0] timestamp, dbg_slot_state0, dbg_slot_state1;
    wire [5:0]  dbg_order_state;
    wire [7:0]  roster_version;
    wire [3:0]  roster_slots_valid;

    integer errors = 0, checks = 0, idx;
    reg [7:0] gen;
    integer saw_ticket, saw_exitpost, saw_refund, saw_release, saw_apply;

    localparam [2:0] SL_TICKETED=3, SL_EXITPEND=4, SL_REFUNDED=5;
    localparam [2:0] ORD_TIX=3;

    travel_benefit_top #(.WINDOW_TICKS(128)) dut (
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

    task check;
        input [127:0] name;
        input cond;
        begin
            checks = checks + 1;
            if (!cond) begin
                errors = errors + 1;
                $display("FAIL [%0s] t=%0t", name, $time);
            end else
                $display("ok   [%0s] t=%0t", name, $time);
        end
    endtask

    task rup;
        input [1:0] s; input [31:0] t;
        begin @(negedge clk); roster_valid=1; roster_slot=s;
              roster_remove=0; roster_token=t; @(negedge clk); roster_valid=0; end
    endtask

    task cmd;
        input [3:0] op; input [31:0] a; input [7:0] b;
        begin
            @(negedge clk);
            while (!cmd_ready) @(negedge clk);
            cmd_valid=1; cmd_op=op; cmd_arg_a=a; cmd_arg_b=b;
            @(negedge clk); cmd_valid=0;
            repeat (3) @(negedge clk);
        end
    endtask

    task seat;
        input [1:0] kind; input [31:0] tok; input [7:0] g;
        begin
            @(negedge p_clk);
            p_seat_packet={tok,kind,g}; p_seat_valid=1;
            @(negedge p_clk);
            while (!p_seat_ready) @(negedge p_clk);
            @(negedge p_clk); p_seat_valid=0;
            repeat (7) @(negedge clk);
        end
    endtask

    task refund;
        input [31:0] tok; input [7:0] g; input [15:0] amt;
        begin
            @(negedge p_clk);
            p_refund_packet={tok,2'h2,g}; p_refund_amount=amt; p_refund_valid=1;
            @(negedge p_clk);
            while (!p_refund_ready) @(negedge p_clk);
            @(negedge p_clk); p_refund_valid=0;
            repeat (10) @(negedge clk);
        end
    endtask

    function [2:0] s0;
        input [1:0] i;
        begin
            case (i)
                0: s0=dbg_slot_state0[2:0];
                1: s0=dbg_slot_state0[5:3];
                2: s0=dbg_slot_state0[8:6];
                default: s0=dbg_slot_state0[11:9];
            endcase
        end
    endfunction

    initial begin
        $dumpfile("build/power.vcd");
        $dumpvars(0, tb_power_cycle);

        // -------- 上电 --------
        por_n=0; rst_n=0;
        repeat (4) @(negedge clk);
        por_n=1; repeat (2) @(negedge clk); rst_n=1;
        repeat (8) @(negedge clk);
        check("boot", boot_done);

        // -------- 名单 + 订单（骑手 R，家属 A/B/C） --------
        rup(0,32'h0100); rup(1,32'h0201); rup(2,32'h0202); rup(3,32'h0203);
        cmd(4'd2, 32'd0, 8'h0F);
        gen = cur_gen;
        check("gen-1", gen===8'd1);
        seat(2'd1, 32'h0201, gen);
        seat(2'd1, 32'h0202, gen);
        seat(2'd1, 32'h0203, gen);
        check("all-4-reserved", ledger_reserved===3'd4 && ledger_free===3'd0);

        // -------- 出票 --------
        cmd(4'd8, 32'd0, gen);
        check("ticketed-4", ledger_ticketed===3'd4);
        check("order-tix", dbg_order_state[2:0]===ORD_TIX);

        // -------- A 退出待退款，然后退款（释放 1 席） --------
        cmd(4'd4, 32'h0201, 8'd0);
        check("A-exitpend", s0(1)===SL_EXITPEND && ledger_pending===3'd1);
        refund(32'h0201, gen, 16'h0500);
        check("A-refunded", s0(1)===SL_REFUNDED);
        check("one-free-released", ledger_free===3'd1);
        check("three-ticketed", ledger_ticketed===3'd3);

        // -------- 断电：por_n 保持（备份域不掉电），仅功能复位 --------
        @(negedge clk); rst_n=0;
        repeat (6) @(negedge clk);
        check("nv-survived-count", nv_evt_count >= 6'd6);
        rst_n=1;
        repeat (10) @(negedge clk);
        check("reboot-done", boot_done);

        // -------- 重建后核对四类状态 --------
        check("order-still-tix", dbg_order_state[2:0]===ORD_TIX);
        check("rider-ticket-kept", s0(0)===SL_TICKETED);
        check("B-ticket-kept", s0(2)===SL_TICKETED);
        check("C-ticket-kept", s0(3)===SL_TICKETED);
        check("A-refund-record-kept", s0(1)===SL_REFUNDED);
        check("ledger-rebuilt-tix", ledger_ticketed===3'd3);
        check("ledger-rebuilt-free", ledger_free===3'd1);
        check("gen-continues", cur_gen===8'd1);

        // -------- NV 流水四类事件齐全 --------
        saw_ticket=0; saw_exitpost=0; saw_refund=0;
        saw_release=0; saw_apply=0;
        for (idx=0; idx<32; idx=idx+1) begin
            nv_evt_addr = idx[4:0];
            @(negedge clk);
            case (nv_evt_rdata[47:44])
                4'd1: saw_ticket=1;
                4'd3: saw_exitpost=1;
                4'd4: saw_refund=1;
                4'd5: saw_release=1;
                4'd6: saw_apply=1;
                default: ;
            endcase
        end
        check("nv-apply", saw_apply==1);
        check("nv-ticket", saw_ticket==1);
        check("nv-exitpost", saw_exitpost==1);
        check("nv-refund", saw_refund==1);
        check("nv-release", saw_release==1);

        // -------- 关闭旧单后，新申请可受理（代际不回卷） --------
        // 名单为易失配置，功能复位后需重新登记（订单凭据仍在 NV）
        rup(0, 32'h0100);
        // 重建后 cur_gen 恢复为 1，新申请产生代际 2；旧槽 CLOSED，新单用另一槽
        cmd(4'd9, 32'd0, gen);
        check("old-closed", dbg_order_state[2:0]===3'd4);
        cmd(4'd2, 32'd0, 8'h01);
        check("new-apply-gen2", cur_gen===8'd2);
        check("new-order-open", dbg_order_state[5:3]===3'd1);

        $display("---- power-cycle checks=%0d errors=%0d ----", checks, errors);
        if (errors!=0) $finish_and_return(1);
        $finish;
    end

    always @(posedge clk) begin
        if (boot_done &&
            (ledger_reserved + ledger_ticketed + ledger_pending) > 3'd4) begin
            $display("FATAL over-issue after reboot t=%0t", $time);
            $finish_and_return(2);
        end
    end

endmodule
