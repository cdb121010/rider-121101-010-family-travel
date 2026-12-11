# 家庭旅行预订控制 RTL 设计说明

## 1. 需求到硬件的映射

| 业务规则 | 硬件实现 |
|---|---|
| 年度 4 枚席位代币，不得超发 | `order_engine` 组合账本 `reserved/ticketed/pending/free`，任何确认先校验 `reserved+ticketed+pending < 4` |
| 一张订单骑手 + 最多 3 家属，最多 4 人 | 每订单 4 个席位槽，槽 0 固定骑手且不可退出 |
| 名额可分两批确认 | 席位独立状态机，服务商回执按令牌逐席确认，无批次数量限制 |
| 候补不是出票 | 候补回执仅写事件流水，席位保持 `WAITING`，不占额度 |
| 出票前退出可转给等候家属 | 退出时扫描同单 `WAITING` 席位，存在则置 `CONFIRM` 并写 `HANDOVER` 流水 |
| 出票后退出保留凭据 | 席位转 `EXITPEND`，令牌与状态保留，额度暂不释放 |
| 凭退款回执才释放余额 | 仅 `EXITPEND` 席位接受退款，转 `REFUNDED`，相邻写 `REFUND`+`RELEASE` 两条流水 |
| 第二订单须等上一订单完结或退回 | `any_open` 时拒绝新申请；`RETURN` 可提前关闭 OPEN 单回收名额 |
| 名单更新不影响已出票订单 | 申请时把名单令牌快照进订单；后续名单变化只影响新申请 |
| 窗口 1024 拍内判定 | 每订单独立计时器，到期自动 `LOCKED`，其后回执一律拒绝 |
| 最多两笔在途 | 两个订单槽；CLOSED 槽凭据保留在 NV，槽位可被新申请复用 |
| 断电可查四类状态 | NV 订单表 + 事件流水仅由 `por_n` 清零，功能复位后自动重建 |

## 2. 时钟域与复位

- `clk`：家庭控制域，名单、订单引擎、NV 存储均在此域。
- `p_clk`：服务商域，频率可与家庭域不同（测试取 10ns / 14ns）。
- 两域之间三条 4 相握手通道 `cdc_handshake`（座位包、退款包、退款金额），
  数据在整个握手期间保持稳定，无需异步 FIFO，任意频率比下只采样一次。
- `rst_n`：功能复位，清零引擎与名单，**不影响** NV 备份域。
- `por_n`：上电复位，唯一能清空 NV 存储的复位，模拟备份电源域。

## 3. 席位与订单状态编码

席位 `sl_state`（3 bit）：

| 值 | 状态 | 占额度 |
|---|---|---|
| 0 | FREE | 否 |
| 1 | WAITING（已申请待服务商确认） | 否 |
| 2 | CONFIRM（已确认，预占代币） | 是，reserved |
| 3 | TICKETED（已出票） | 是，ticketed |
| 4 | EXITPEND（出票后退出，待退款） | 是，pending |
| 5 | REFUNDED（已退款，凭据保留） | 否 |

订单 `ord_state`（3 bit）：FREE=0, OPEN=1, LOCKED=2, TICKETED=3, CLOSED=4。

账本恒等式：`free = 4 - reserved - ticketed - pending`，
仅统计在途订单（OPEN/LOCKED/TICKETED），CLOSED 订单凭据保留但额度已回收。

## 4. NV 存储布局

事件流水为 8 槽环形 FIFO（引擎内）后写入 `nv_store` 的 32 项事件区，
每条 48 bit：`type[47:44] | timestamp[43:32] | genslot[31:24] | code[23:16] | amount[15:0]`。

订单表每项 192 bit：

```
[191:164] 保留 28   [163:156] 名单版本 rver
[155:148] 代际 gen  [147:140] 订单状态(低3位有效)
[139:128] 4 席位 x 3bit   [127:0] 4 令牌 x 32bit
```

`genslot` 事件字段压缩为 `{gen[5:0], slot[1:0]}` 共 8 bit。

重建 FSM 依次读两个订单表项恢复令牌、席位、订单状态、代际；
断电时仍 OPEN 的订单恢复为 LOCKED（窗口已失效）。代际计数器恢复为已存最大代际。

## 5. 引擎微结构

`order_engine` 采用「组合决策 + 单一时序提交」两段式：

- 组合块 `always @(*)` 计算全部下一态 `n_*`、错误脉冲、事件字、NV 写请求；
  所有分支局部变量与循环索引在块首赋默认值，保证零隐式锁存。
- 时序块唯一提交 `n_* -> ord_*`，每个寄存器单一驱动。
- NV 回写数据在独立 `always @(*)` 中直接拼接（不经过函数返回宽向量），
  与写使能同拍同源，避免宽度错配和 X 传播。

## 6. 验证与综合

- `tb/tb_travel.v`：69 项自校验，覆盖名单版本化、分批确认、候补不占权益、
  出票前交接、出票后退出+退款释放、抢先申请拒绝、窗口到期、超发拦截、
  CLOSED 槽复用、名单快照隔离，并含运行期超发守护。
- `tb/tb_power_cycle.v`：27 项自校验，断电后核对出票/待退款/余额释放/新申请，
  以及 NV 流水中 APPLY/TICKET/EXITPOST/REFUND/RELEASE 五类记录齐全。
- 综合：`sh run.sh synth travel_benefit_top rtl/*.v`，
  Yosys `select -assert-none t:$dlatch t:$adlatch` 保证无锁存，
  全部存储元素综合为带异步复位的边沿 D 触发器，`check -assert` 通过。
- 一键回归：`sh run.sh all`。

## 7. 文件清单

```
rtl/sync_bits.v         两级同步器
rtl/cdc_handshake.v     4 相握手跨时钟域通道
rtl/family_roster.v     版本化 4 槽家庭名单
rtl/nv_store.v          备份电源域事件流水 + 订单表
rtl/order_engine.v      预订控制核心（状态机/账本/重建）
rtl/travel_benefit_top.v 顶层集成
tb/tb_travel.v          功能场景自校验
tb/tb_power_cycle.v     断电恢复自校验
```
