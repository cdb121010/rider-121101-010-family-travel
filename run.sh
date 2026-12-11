#!/bin/sh
set -eu
mkdir -p build
case "${1:-}" in
    replay)
        case_name=${2:-normal}
        case "$case_name" in normal|boundary) ;; *) exit 2 ;; esac
        iverilog -g2005 -s trace_tb -P "trace_tb.FILE=\"samples/$case_name.hex\"" -o build/trace.vvp fixture/trace_rom.v fixture/trace_tb.v
        vvp build/trace.vvp
        test -s build/input.vcd
        ;;
    synth-fixture)
        yosys -Q -p 'read_verilog fixture/trace_rom.v; hierarchy -check -top trace_rom; proc; select -assert-none t:$dlatch t:$adlatch; synth -top trace_rom; check -assert; write_json build/fixture.json' > build/fixture-synth.log
        test -s build/fixture.json
        ;;
    synth)
        shift
        top=${1:?top module required}
        shift
        test "$#" -ge 1
        yosys -Q -p "read_verilog $*; hierarchy -check -top $top; proc; select -assert-none t:\$dlatch t:\$adlatch; synth -top $top; check -assert; write_json build/netlist.json" > build/synth.log
        test -s build/netlist.json
        ;;
    verify)
        # 产品 RTL 自校验回归：功能场景 + 断电恢复，失败即非零退出
        RTL="rtl/sync_bits.v rtl/cdc_handshake.v rtl/family_roster.v rtl/nv_store.v rtl/order_engine.v rtl/travel_benefit_top.v"
        iverilog -g2005 -o build/tb_travel.vvp $RTL tb/tb_travel.v
        vvp build/tb_travel.vvp | tee build/verify-travel.log
        vvp build/tb_travel.vvp | grep -q "errors=0"
        iverilog -g2005 -o build/tb_pwr.vvp $RTL tb/tb_power_cycle.v
        vvp build/tb_pwr.vvp | tee build/verify-power.log
        vvp build/tb_pwr.vvp | grep -q "errors=0"
        test -s build/travel.vcd
        test -s build/power.vcd
        ;;
    all)
        # 一键：fixture 重放 + 产品回归 + 顶层综合
        sh run.sh replay normal
        sh run.sh verify
        sh run.sh synth travel_benefit_top \
            rtl/sync_bits.v rtl/cdc_handshake.v rtl/family_roster.v \
            rtl/nv_store.v rtl/order_engine.v rtl/travel_benefit_top.v
        ;;
    *) echo 'Usage: sh run.sh replay normal|boundary; sh run.sh synth-fixture; sh run.sh synth TOP RTL...; sh run.sh verify; sh run.sh all' >&2; exit 2 ;;
esac
