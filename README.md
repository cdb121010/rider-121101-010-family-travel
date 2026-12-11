# 骑手家庭出行福利的多人同行与预约变更

用于新型就业形态服务权益终端的数字硬件工程。

`protocol.md` 说明接口信息和合成来件。`samples` 中的输入为本地合成事件，可替换为其他号码、时序及有效范围。环境需 Icarus Verilog 11.0、Yosys 0.23 和 POSIX shell。

运行 `sh run.sh replay normal` 或 `sh run.sh replay boundary` 可重放来件并查看 `build/input.vcd`。`sh run.sh synth-fixture` 仅综合非产品输入 ROM，以检查工具入口。

产品 RTL 完成后可用 `sh run.sh synth <顶层模块名> <Verilog 源文件列表>` 检查层级、意外锁存器和综合网表。此入口不会替代产品功能验证。

## 产品 RTL（家庭旅行预订控制）

- `rtl/`：可综合产品源码，顶层 `travel_benefit_top`。设计细节见 `docs/design.md`。
- `tb/tb_travel.v`：功能场景自校验（名单更新、分批确认、出票前后退出、退款、
  抢先申请、窗口到期、超发拦截、名单快照隔离）。
- `tb/tb_power_cycle.v`：断电恢复自校验（出票/待退款/余额释放/新申请四类状态）。

常用命令：

```
sh run.sh verify     # 两个自校验测试台 + 波形生成，失败即非零退出
sh run.sh synth travel_benefit_top rtl/sync_bits.v rtl/cdc_handshake.v \
    rtl/family_roster.v rtl/nv_store.v rtl/order_engine.v rtl/travel_benefit_top.v
sh run.sh all        # fixture 重放 + 产品回归 + 顶层综合一键完成
```

波形输出 `build/travel.vcd` 与 `build/power.vcd`，同波形含座位包、退款包、
权益账本（reserved/ticketed/pending/free）与每单席位状态，可直接核对。
