# 可观测性（Observability）

Quanta 的可观测性由 **日志 / 指标 / 链路** 三部分组成：引擎在进程内完成采集与轻量输出，由 Grafana Alloy（OTel Collector 发行版）统一收口、转换并转发到远端（Prometheus / OpenObserve / Loki / Tempo / Jaeger 等）。

本文按 **总体架构 → 日志 → 指标 → 链路 → 运维拓扑 → 方案与评估 → 测试验证 → 文件引用** 组织。

| 层级 | 主要文件                                                                                                                         | 职责                                                    |
| -- | ---------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------- |
| 日志 | `extend/lualog`、`script/basic/logger.lua`、`script/driver/loki.lua`、`script/driver/webhook.lua`                               | 异步落盘日志；可选直推 Loki；webhook 告警                           |
| 指标 | `script/feature/metric.lua`、`script/driver/prometheus.lua`、`script/driver/prometheus_pull.lua`、`server/center/metric_sd.lua` | 采集协议流量与业务指标；push（remote write）/ pull（`/metrics`）；服务发现 |
| 链路 | `script/basic/trace.lua`、`script/feature/span.lua`、`script/feature/chain.lua`、`script/feature/trace_exporter.lua`            | Span / Chain 池化复用；zipkin 格式异步批量导出                     |
| 配置 | `bin/config/template/share.conf`、`bin/config/environ/quanta.conf`、`bin/config/*.conf`                                        | 环境变量模板与实例配置                                           |

---

## 1. 总体架构

设计原则：**quanta 负责采集与稳定、轻量的输出；协议转换、批量、重试、路由全部交给 Alloy 与后端。**

```mermaid
flowchart LR
    subgraph QUANTA["quanta 进程（每进程 / 每实例）"]
        L["日志 logger<br/>→ logs/[service]-[index]/*.log"]
        M["指标 metric<br/>QUANTA_METRIC_MODE"]
        T["链路 trace<br/>trace_exporter（批量+池化）"]
    end

    subgraph ALLOY["Grafana Alloy"]
        AL["loki.source.file<br/>（日志）"]
        AM["discovery.http + prometheus.scrape<br/>（指标，pull）"]
        AR["prometheus.receive_http<br/>（指标，push 兜底）"]
        AZ["otelcol.receiver.zipkin<br/>→ batch → otlp exporter"]
    end

    L -->|文件采集| AL
    M -->|"GET /metrics（Mode=2）"| AM
    M -->|"remote write（Mode=1）"| AR
    T -->|"zipkin PB / JSON"| AZ

    AL --> BK1["Loki / OpenObserve"]
    AM --> BK2["Prometheus / OpenObserve"]
    AR --> BK2
    AZ --> BK3["Tempo / OpenObserve / Jaeger"]
```

要点：

- **指标为 pull 优先、push 兜底**：`QUANTA_METRIC_MODE=2` 时进程暴露 `/metrics`，由 Alloy `discovery.http` 从 center 拉取全部实例地址后 `prometheus.scrape`；仅当无法入站时用 `QUANTA_METRIC_MODE=1` 推给 Alloy `prometheus.receive_http`。
- **指标/日志/链路三选一或多选独立配置**，互不依赖。
- **一件事只在一个位置做**：日志推送能力（`QUANTA_LOKI_URL`）保留为兜底，**不要与 Alloy 文件采集同时开启**；指标不要同时开 pull 与 push 指向同一存储。
- **不向业务面暴露运维端点**：`/metrics` 与 `/metrics/targets` 仅供内网采集。

---

## 2. 配置总览

配置文件：`bin/config/environ/quanta.conf`（模板变量参考）、`bin/config/share.conf`（公共环境变量，由 `bin/config/template/share.conf` 生成）。  
启动参数 `--key=value` 会转为 `QUANTA_KEY` 大写环境变量（横线要写成下划线，如 `--metric_mode=2` → `QUANTA_METRIC_MODE=2`）。

| 环境变量                                                        | 默认值                                  | 说明                                                                           |
| ----------------------------------------------------------- | ------------------------------------ | ---------------------------------------------------------------------------- |
| `QUANTA_METRIC_MODE`                                        | `0`                                  | 指标模式：`0` 关闭（不加载 `metric.lua`）、`1` push（remote write）、`2` pull（暴露 `/metrics`） |
| `QUANTA_METRIC_ADDR`                                        | `0.0.0.0:9101`                       | pull 模式监听地址；端口按 `QUANTA_PORT - 1` 偏移（`INDUCE`）                               |
| `QUANTA_METRIC_ADVERTISE`                                   | 空                                    | pull 模式对外公告地址（服务发现用）；默认 监听 IP（通配时取 `quanta.host`/`QUANTA_HOST_IP`）+ 实际端口     |
| `QUANTA_PROMETHEUS_URL`                                     | 空                                    | push 模式 remote write 地址；模式 1 且无该值时不启动推送                                      |
| `QUANTA_PROMETHEUS_AUTH`                                    | 空                                    | 直接作为 `Authorization` 头                                                       |
| `QUANTA_PROMETHEUS_USER` / `QUANTA_PROMETHEUS_PASSWD`       | 空                                    | 自动拼 `Basic` 认证（OpenObserve 常用）                                               |
| `QUANTA_CHAIN_PB_URL`                                       | 空                                    | zipkin protobuf 接口（优先）                                                       |
| `QUANTA_CHAIN_JS_URL`                                       | 空                                    | zipkin JSON 接口（`QUANTA_CHAIN_PB_URL` 未配置时使用）                                 |
| `QUANTA_LOKI_URL`                                           | 空                                    | 日志直推 Loki 地址（与 Alloy 采集二选一）                                                  |
| `QUANTA_WECHAT_URL` / `QUANTA_DING_URL` / `QUANTA_LARK_URL` | 空                                    | webhook 告警地址（`driver/webhook.lua`，见 §3.4）                                    |
| `QUANTA_LOG_PATH`                                           | `./logs/`（Linux `/var/quanta/logs/`） | 日志根目录                                                                        |
| `QUANTA_LOG_LVL`                                            | `1`（DEBUG）                           | 日志级别：1=DEBUG 2=INFO 3=DUMP 4=WARN 5=ERROR 6=FATAL                            |
| `QUANTA_LOG_LINE`                                           | `100000`                             | 单日志文件最大行数                                                                    |
| `QUANTA_LOG_ROLL`                                           | `1`（DAILY）                           | 滚动类型：`0` 按小时、`1` 按天                                                          |
| `QUANTA_LOG_TIME`                                           | `648000`（秒）                          | 日志文件清理阈值                                                                     |
| `QUANTA_GM_HTTP`                                            | 空（center 默认 `0.0.0.0:10301`）         | center 运维/服务发现 HTTP（含 `/metrics/targets`）                                    |

> 旧的 `QUANTA_METRIC`、`QUANTA_METRIC_PULL` 已删除，统一为 `QUANTA_METRIC_MODE`。

---

## 3. 日志

### 3.1 落盘（主路径）

- 由 `extend/lualog` 异步写盘（每线程无锁队列 + 后台写线程），业务不阻塞。
- 目录：`<QUANTA_LOG_PATH>/<QUANTA_SERVICE>-<QUANTA_INDEX>/`
- 文件名：`<QUANTA_SERVICE>-<YYYYMMDD-HHMMSS>.<mmm>.p<pid>.log`
- 行格式：
  ```text
  [YYYY-MM-DD HH:MM:SS.mmm][<thread>][<LEVEL>][T-<trace_id>] <message>
  ```
  当前协程存在 trace 时自动带 `[T-<trace_id>]`（与链路同一 trace_id，可用于日志/链路下钻）；否则无该列（`[T-...]` 字段由 `logger` 从 `quanta.trace_id()` 注入）。
- ERROR 及以上级别额外写入级别目标目录（`<service>-<index>/error/`，由 `log.add_lvl_dest(LOG_LEVEL.ERROR)` 开启）。
- 清理：`logger.clean()` 按 `QUANTA_LOG_TIME` 清理过期 `.log`。
- 日志 API：`logger.info/warn/err/debug/dump/fatal(fmt, ...)`（`{}` 占位，非 `{}` 之外的 `%` 格式），`logger.add_monitor(obj, level)` 注册日志监控回调（`obj:collect_log(content, level_name)`）。

### 3.2 运维采集（推荐）

- 由 Alloy 的 `loki.source.file`（配合 `local.file_match`）采集 `<QUANTA_LOG_PATH>/*/*.log`，用 `loki.process` 做时间/级别解析与多行合并，再 `loki.write` 到 Loki 或 OpenObserve。
- 建议从目录/文件名映射标签：`service`（目录前缀）、`index`（目录序号）；`level` 从行内解析。
- positions 文件持久化，避免重启重复采集；日志滚动/删除由 Alloy 的 rotate/truncate 检测处理。

### 3.3 可选直推 Loki（`QUANTA_LOKI_URL`）

- `logger.init()` 检测到 `QUANTA_LOKI_URL` 后加载 `script/driver/loki.lua`。
- 收集所有级别日志（stream 标签：`module=log, level, pid, name, host, thread, service`）以及 TCP 协议收发消息（`module=proto, type=recv/send`），每秒或累计条数阈值（`MAX_LOKI_CNT=100`）批量 JSON POST 到 Loki push 接口。
- **仅在无 Alloy 或应急兜底时开启**，不要与文件采集同时使用。

### 3.4 webhook 告警（`script/driver/webhook.lua`）

| 环境变量 | 平台 | 发送方法 | 消息格式 |
| --- | --- | --- | --- |
| `QUANTA_WECHAT_URL` | 企业微信 | `wechat_log` | `msgtype="text"`，支持 `@`、`at_mobiles` / `at_members` |
| `QUANTA_DING_URL` | 钉钉 | `ding_log` | `msgtype="text"`，支持 `at_mobiles` / `at_all` |
| `QUANTA_LARK_URL` | 飞书 | `lark_log` | `msg_type="text"` |

- 按上表顺序择一启用（企业微信 > 钉钉 > 飞书），设置后通过 `logger.add_monitor(self)` 接入日志监控；标题为 `host | service`（`luabus.host()` 或 `QUANTA_HOST_IP` + `quanta.service_name`）。
- 内置 10 分钟窗口的频率限制（`LIMIT_COUNT=3`，按调用位置计数），用于业务/监控主动推告警；HTTP 发送由 `thread_mgr:fork` 异步执行，不阻塞业务协程。

---

## 4. 指标（Metric）

### 4.1 模式与启动

`script/kernel.lua`：`environ.number("QUANTA_METRIC_MODE", 0) > 0` 时才 `import("feature/metric.lua")`，模式 0 零开销。

| 模式   | 值   | 行为                                                                                   |
| ---- | --- | ------------------------------------------------------------------------------------ |
| 关闭   | `0` | 不加载模块                                                                                |
| push | `1` | 每 5s 将快照编码为 Prometheus remote write（snappy+protobuf）推送到 `QUANTA_PROMETHEUS_URL`      |
| pull | `2` | 启动 HTTP 服务（`QUANTA_METRIC_ADDR/metrics`）暴露 Prometheus 文本格式；同时把端点写入服务注册信息供 Alloy 自动发现 |

内部结构：`Metric`（singleton，`quanta.metric`）负责采集与快照；`driver/prometheus.lua` 负责 push；`driver/prometheus_pull.lua` 负责 pull HTTP 与文本渲染。`Metric:snapshot()` 输出按指标名、标签排序的样本列表，供两个驱动共用；`Metric:upgrade()` 处理热更时旧实例字段补齐。

### 4.2 内置指标与标签

| 指标名                   | 类型      | 标签                                                                                        | 含义                  |
| --------------------- | ------- | ----------------------------------------------------------------------------------------- | ------------------- |
| `traffic_bytes_total` | counter | `type`（`rpc_recv/rpc_send/pb_recv/pb_send`）、`protocol`（rpc 方法名 / pb 命令名，未知时为 cmd_id）、公共标签 | 网络协议累计字节数           |
| `traffic_count_total` | counter | 同上                                                                                        | 网络协议累计消息数           |
| `dau`                 | gauge   | 自定义 + 公共标签                                                                                | 日活跃用户数（业务上报，见 §4.4） |
| `ccu`                 | gauge   | 自定义 + 公共标签                                                                                | 当前在线用户数（业务上报）       |

- 协议采集入口（事件触发器，原有接口不变）：`on_recv_rpc_message(rpc, recv_len)`、`on_send_rpc_message(rpc, send_len)`、`on_recv_tcp_message(message)`、`on_send_tcp_message(cmd_id, body, send_len)`。
- **公共标签**（所有指标自动携带，按名称排序输出）：  
  `host`（主机名/IP）、`service`（`quanta.service_name`）、`process`（`quanta.name`，如 `lobby-1`）、`cluster`、`region`、`env`。
- **不设置 `instance`**：避免与 Prometheus 抓取目标自动注入的 `instance="host:port"` 冲突（否则会被重命名为 `exported_instance`）。多实例区分靠抓取目标的 `instance` 与应用的 `process`。
- 指标覆盖：`traffic_*` 为累计值（counter），pull 直接暴露累计值；push 每 5s 推当前累计值；`dau/ccu` 为 gauge。


### 4.3 业务指标 API（通用）

业务在采集点直接调用（或通过事件通道）：

```lua
-- 计数器：累加
quanta.metric:inc_counter("order_create_total", 1, { channel = "alipay" })
-- 仪表盘：设值 / 增减
quanta.metric:set_gauge("queue_size", 128, { worker = "lobby" })
quanta.metric:add_gauge("online_users", 1, { gate = "gw-1" })
-- 通用上报（kind: "counter"(默认) / "gauge" / "gauge_add"）
quanta.metric:report_event("match_total", 1, { mode = "rank" }, "counter")
```

事件通道（业务无需依赖 metric 模块，用 `event_mgr:notify_trigger`）：

```lua
event_mgr:notify_trigger("on_metric_event", "name", value, labels, kind) -- 通用
event_mgr:notify_trigger("on_metric_dau", 1, { scope = "lobby" })         -- 预留：DAU（当日累计 +1）
event_mgr:notify_trigger("on_metric_ccu", 1, { scope = "lobby" })         -- 预留：CCU（上线 +1 / 下线 -1）
```

`labels` 为普通 Lua 表（字符串/数字），`tostring` 后与公共标签合并；同名同标签的系列唯一。

### 4.4 DAU / CCU 预留接口与口径

- 指标名约定：`dau`、`ccu`（gauge，已内置 HELP 文案）。
- 接口已预留（`Metric:on_metric_dau(delta, labels)`、`Metric:on_metric_ccu(delta, labels)`，默认 `delta=1/0`），业务侧只需在对应事件处触发：
  - DAU：玩家当日**首次**活跃时触发（`lobby_servlet` 的 `on_login_success(player_id, player)` 是合适接入点）；需要业务按 `player_id` 做当日去重（跨进程/重启不重复计数），分布式建议用 Redis 按天 key（SET/bitmap/HyperLogLog）汇总后 `set_gauge("dau", count)`，而不是各进程累加后求和。
  - CCU：玩家上线/下线时触发（`rpc_player_login`/`rpc_player_logout` 等）；或由在线服务/网关定时 `set_gauge("ccu", 当前在线数)`，这种口径更稳（不受重启影响）。
- 多点汇总：`sum by (service) (ccu)`、`sum(dau)`（在进程内去重前提下）。

### 4.5 pull 模式（`/metrics`）

- 启动：`QUANTA_METRIC_MODE=2`；监听 `QUANTA_METRIC_ADDR`（默认 `0.0.0.0:9101`，端口按 `QUANTA_PORT` 偏移）。
- 端点：`GET /metrics`，`Content-Type: text/plain; version=0.0.4; charset=utf-8`。
- 样例：
  ```text
  # HELP traffic_bytes_total Total network traffic bytes by protocol.
  # TYPE traffic_bytes_total counter
  traffic_bytes_total{cluster="1",env="develop",host="192.168.0.109",process="lobby-1",protocol="rpc_heartbeat",region="1",service="lobby",type="rpc_recv"} 150
  ```
- 标签值转义：`\` → `\\`、`"` → `\"`、换行 → `\n`；标签按名称排序；同指标只输出一次 `HELP/TYPE`；浮点按 `%.14g`、整数直接输出。
- 健康检查：任意 `GET /metrics` 返回 200 即可；未注册路径返回 404 文本。
- **需要 `bin/proto/prometheus.pb` 仅与 push 相关**：pull 不加载 pb，无 pb 也可用。

### 4.6 push 模式（remote write）

- 启动：`QUANTA_METRIC_MODE=1` + `QUANTA_PROMETHEUS_URL`。
- 协议：`POST`，`Content-Type: application/x-protobuf`，`Content-Encoding: snappy`，`X-Prometheus-Remote-Write-Version: 0.1.0`，请求体为 `prometheus.WriteRequest`。
- 依赖 `bin/proto/prometheus.pb`（`proto/prometheus.bat` 用 `protoc --descriptor_set_out` 生成，被 `.gitignore` 忽略）；**加载失败会自动禁用 push 并打 ERROR 日志**（不影响 pull）。
- 认证：`QUANTA_PROMETHEUS_AUTH` 直接给头值；或 `QUANTA_PROMETHEUS_USER`/`PASSWD` 自动拼 `Basic`。
- 远端地址示例：
  - Prometheus：`http://<prometheus>:9090/api/v1/write`（需 `--web.enable-remote-write-receiver`）
  - Alloy `prometheus.receive_http`：`http://<alloy>:9999/api/v1/metrics/write`（注意路径是 `/api/v1/metrics/write`，由 Alloy 转 `prometheus.remote_write`，见 §6.2）
  - OpenObserve：`http://<host>:5080/api/<org>/prometheus/api/v1/write`（Basic 认证：`QUANTA_PROMETHEUS_USER=<email>`、`QUANTA_PROMETHEUS_PASSWD=<password/token>`）
- 发送策略：`dirty` 标记（有变化才发）；失败保留 `dirty` 下个 5s 周期重试（counter 累计值语义下不丢数据）；失败日志 60s 限频。

### 4.7 服务发现（center → Alloy）

pull 模式下，进程启动后把对外公告地址写入注册信息 `quanta.node_info.metrics`（`"host:port"`），随 `rpc_register` 发送给 center；未启用 pull 时该字段为 `nil`（不上报）。

- **地址推导**（`PrometheusPull:build_advertise`）：`QUANTA_METRIC_ADVERTISE`（最高优先）> 监听 IP（若为 `0.0.0.0`/`::` 取 `quanta.host`/`QUANTA_HOST_IP`）+ 实际监听端口（含 `QUANTA_PORT` 偏移）。NAT/域名场景用 `QUANTA_METRIC_ADVERTISE` 显式指定。
- **center 端点**：`GET http://<center>:<QUANTA_GM_HTTP>/metrics/targets`，返回 Prometheus HTTP SD JSON（按 `service/cluster/region` 分组、过滤未暴露节点、地址去重、排序；空为 `[]`）：
  ```json
  [
    { "targets": ["10.0.0.11:9101", "10.0.0.11:9102"], "labels": { "service": "lobby", "cluster": "1", "region": "1" } }
  ]
  ```
- 生成逻辑在 `server/center/metric_sd.lua`（`MetricSD.build(service_list)`），由 `center_mgr` 的运维 HTTP 提供；**无鉴权，仅内网暴露**。
- center 自身不注册节点（`QUANTA_DISCOVER=0`），如需采集 center 指标请手工加 target。

Alloy 自动发现示例：

```alloy
discovery.http "quanta" {
  url              = "http://center:10301/metrics/targets"
  refresh_interval = "30s"
}
prometheus.scrape "quanta" {
  targets    = discovery.http.quanta.targets
  job_name   = "quanta"
  forward_to = [prometheus.remote_write.default.receiver]
}
prometheus.remote_write "default" {
  endpoint {
    url = "http://prometheus:9090/api/v1/write"
  }
}
```

### 4.8 多点采集与汇总

每个进程（服务×实例）都是独立采集点，三者通过公共标签区分：`cluster / region / service / process` + 抓取目标的 `instance`。后端按任意维度聚合：

```promql
# 各服务协议流量速率
sum by (service) (rate(traffic_bytes_total[1m]))
# 各服务消息数速率
sum by (service) (rate(traffic_count_total[1m]))
# 全局 CCU / DAU
sum(ccu)
sum(dau)
# 实例视角
sum by (process) (ccu)
```

### 4.9 按日取最高 DAU / CCU 曲线（方案）

- 前提：`dau`、`ccu` 为 gauge，5s 周期采集；DAU 需业务按日去重（见 §4.4）。峰值精度 = 采集/抓取间隔。
- **方案 A（直接查，无需额外落库）**：Grafana + Prometheus，`query = max_over_time(sum(ccu)[1d])`、`step = 1d`，即每个点取过去 24h 的全局峰值；DAU 同理 `max_over_time(sum(dau)[1d])`。
  - 注意：`[1d]` 是相对评估时刻的**滑动窗口**，不是自然日；需要自然日时用 `@` 锚定到每天 23:59:59（或配合 recording rule），并统一时区。
  - 多实例必须先 `sum` 再取峰值（`max_over_time(sum(ccu)[1d])`）；`sum(max_over_time(ccu[1d]))` 语义是“各实例各自峰值求和”，不是全局峰值。
- **方案 B（自然日峰值落库，推荐）**：每日 00:02 跑一次昨日峰值，写入一条日峰值序列（如 `ccu_daily_peak{date="2026-12-27"}` / `dau_daily_peak`）或落 MySQL 日表，再画折线：
  - PromQL：`max_over_time(sum(ccu)[1d] @ <昨日最后一刻>)`
  - OpenObserve SQL（示意，字段名以实际为准）：
    ```sql
    SELECT date_trunc('day', _timestamp, 'Asia/Shanghai') AS day, max(peak) AS ccu_peak
    FROM (按 5s 桶先聚合本桶内各实例 ccu 之和) t
    GROUP BY day ORDER BY day
    ```
- 口径提醒：CCU 若由单个在线服务上报全局值，则无需 `sum`；若各进程上报局部在线数，必须“先 sum 后 max”。

---

## 5. 链路（Trace）

### 5.1 模型与 API

- 一个 `Chain` 对应一条 trace（`trace_id = guid`，导出为 32 位 hex / 8-16 字节二进制）；`Span` 通过 `parent_id` 组成树。
- 业务用法（`Span` 是 `to-be-closed` 对象，离开作用域自动结束并上报）：

```lua
local span<close> = quanta.traceing("match_start")
span:add_tag("mode", "rank")
span:add_annotation("enter")
-- 当前链路信息
local hex = quanta.trace_id()            -- 分享用 hex（日志 [T-...] 同此值）
local trace_id, span_id = quanta.extract_trace()
```

- 自动建链：`quanta.traceing(name)` 在当前协程无链时自动创建根链（`quanta.new_trace()` 等价）；根 span 关闭后链路收尾，`quanta.trace_id()` 恢复为空。
- 跨进程透传：RPC 协议头自动携带 `(trace_id, span_id)`；服务端 `resume_trace(trace_id, span_id)` 恢复同 trace 的链并绑定到处理协程（`bind_trace`），子 span 以调用方 span 为 `parent_id`；`thread_mgr:fork` 也会自动绑定/收尾链路（由 `chain.forked` 标记）。**同进程多线程/多协程跨边界时用 `extract_trace` / `resume_trace` 或 `fork` 透传，不要各自新建根。**
- `local_endpoint` 的服务名格式：`<quanta.name><pid>[<thread>.<tid>]`（如 `lobby-1<12345>[quanta.1]`），便于在 Jaeger/Tempo 区分进程与线程。

### 5.2 导出格式与配置

| 变量                    | 格式                                     | 说明                                         |
| --------------------- | -------------------------------------- | ------------------------------------------ |
| `QUANTA_CHAIN_PB_URL` | zipkin v2 **protobuf**（`zipkin.spans`） | 优先；`Content-Type: application/x-protobuf`  |
| `QUANTA_CHAIN_JS_URL` | zipkin v2 **JSON** 数组                  | PB 未配置时使用；`Content-Type: application/json` |

- `span_id` 为 64 位：`高位 random(32) | 低位 trace_time`；`parent_id` 为 0 时根 span 不输出该字段。
- 每个 span 关闭即进入导出队列；**同一 trace 的不同进程/不同协程各发自己的 span 批次**——zipkin/OTLP 按 `trace_id` 存储、按 `parent_id` 组装，Alloy（`otelcol.receiver.zipkin` → `otelcol.exporter.otlp`）是无状态转发，天然支持分段发送；Jaeger/Tempo 查询时即可看到整棵树。
- 分段发送成立的前提：`trace_id` 全链路一致（32 hex 或 16 字节）；`span_id` 在 trace 内唯一；`parent_id` 指向调用方 span（跨进程必须透传）；每条 trace 只有一个根（下游不要各自建根）。
- 已知语义：发送失败默认丢弃（fire-and-forget，trace 可丢）；日志 60s 限频。

### 5.3 异步批量与对象复用（Lua 层）

`script/feature/trace_exporter.lua`（单例 `quanta.trace_exporter`）：

| 项    | 值 / 行为                                                                                                                       |
| ---- | ---------------------------------------------------------------------------------------------------------------------------- |
| 批量阈值 | `batch_spans = 512`（达到即调度导出协程）                                                                                               |
| 定时兜底 | `on_second`（每秒）：有积压则调度导出协程                                                                                                   |
| 队列上限 | `MAX_PENDING_SPANS = 16384`，超出丢弃当前 span 并计数（`dropped`）                                                                       |
| 导出执行 | `schedule_flush()` → `thread_mgr:fork(flush_task)` 独立协程；`flush()` 内完成「编码 → 回收 span → `http_client:call_post`」，不占用业务协程等待 HTTP |
| 双缓冲  | `active` / `spare` 交换：编码/发送期间新 span 进另一个槽                                                                                    |
| 复用   | `ctxs` 数组、`req_buf` 请求表、每个 span 自带 `ctx` 表，flush 前 `table.clean` 原地复用                                                        |
| 失败处理 | 返回失败仅记日志（60s 限频），不重试、不清业务数据                                                                                                  |

`script/feature/span.lua` / `chain.lua` 的池化：

- `Span.acquire(name, chain)` / `Span.release(span)`：Span 对象池；`tags`、`annotations`、`ctx` 表随对象复用（`table.clean` 清空，不重建）。
- Span 关闭时 `close_span(chain)` **固化** `duration`、`full_id`、`full_parent_id`、`trace_bin/trace_hex`，此后编码/发送不再依赖 `chain`；`Span` 无需跨批持有 Chain。
- `Chain.acquire(span_id, trace_id)` / `Chain.release()`：Chain 对象池；`Chain` 不再存 spans。root 结束走 `end_trace()`（清 `CHAIN_INFOS[co]`，非 fork 链立即回收）；fork 协程持有的链由 `thread_mgr` 在协程结束时调 `output()` 统一回收（`bind_trace` 设 `forked=true`，避免重复回收）。
- 未做（后续可选）：C 侧直接序列化（复用 `lpbuf` 零 Lua 临时对象）、`annotation` 元素表池化、客户端采样。当前每 span 仍有 `guid_tohex`/`guid_tobin` 生成的 id 字符串与注释表等临时对象，但对象池 + 批量编码已显著降低分配频次。

### 5.4 采样现状与尾部采样说明

- 当前**未实现采样**：每条 trace 全部发送。
- **Head sampling**：请求入口按比例/接口决定采不采（简单、无状态，但看不到最终结果，可能丢错误/慢链路）。
- **Tail sampling**：在 collector（Alloy `otelcol.processor.tail_sampling`）侧把同 `trace_id` 的 span 在内存中缓存一个窗口（`decision_wait`，常见 10–30s），trace 结束后按整体策略决策：`status=ERROR` 保留、耗时 > 2s 保留、指定接口/租户保留、其余按比例保留。
  - 代价：内存缓存 + 导出延迟；**同一 trace 的所有 span 必须汇到同一个采样实例**（多实例需按 `trace_id` 一致性路由）；依赖 OTLP 数据（zipkin 经 Alloy receiver 转换后即可处理）。
  - 也正因为此，**只有启用 tail sampling 才会对“各进程各自发送”提出路由约束**；不启用时 Alloy 多实例无状态转发即可。
- 建议：起步用 Alloy 尾采样或客户端按接口 head sampling；`HELP`/关键接口 100% 保留，普通请求按比例。

---

## 6. 运维拓扑、Alloy 与后端

### 6.1 拓扑总览

推荐拓扑：**quanta 只输出，Alloy 统一收口，后端按职责存储与查询**。

| 信号 | quanta 侧                                      | Alloy 侧                                                                                                                    | 后端（可替换）                      |
| -- | --------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------- | ---------------------------- |
| 日志 | 写 `<QUANTA_LOG_PATH>/<service>-<index>/*.log` | `local.file_match` + `loki.source.file` → `loki.process` → `loki.write`                                                    | Loki / OpenObserve（O2）       |
| 指标 | pull：`/metrics`；push：remote write 兜底          | `discovery.http` + `prometheus.scrape` → `prometheus.remote_write`；或 `prometheus.receive_http` → `prometheus.remote_write` | Prometheus / OpenObserve（O2） |
| 链路 | zipkin PB/JSON 推 Alloy                        | `otelcol.receiver.zipkin` → `otelcol.processor.batch` → `otelcol.exporter.otlp` / `otlphttp`                               | Tempo / OpenObserve（O2）      |

后端与工具职责一句话：

| 组件                  | 角色             | 说明                                                              |
| ------------------- | -------------- | --------------------------------------------------------------- |
| **Grafana Alloy**   | 采集 / 转换 / 转发网关 | OTel Collector 发行版；日志文件采集、指标抓取与接收、zipkin→OTLP 转换；换后端只改 Alloy 配置 |
| **Loki**            | 日志后端           | 存日志、LogQL 查询                                                    |
| **Prometheus**      | 指标后端           | TSDB + PromQL +（可选）告警                                           |
| **Tempo**           | 链路后端           | 存 trace、TraceQL 查询（Grafana 数据源）                                 |
| **OpenObserve（O2）** | 一体化后端          | 单服务承载日志 / 指标 / 链路，自带 SQL / PromQL 查询与 UI；适合快速落地或替代上面三件套         |


### 6.2 Grafana Alloy（统一采集/转换网关）

**组件职责**

| 组件 | 作用 | 上游 | 下游 |
| --- | --- | --- | --- |
| `local.file_match` | 按 glob 生成日志采集目标 | 日志路径配置 | `loki.source.file` |
| `loki.source.file` | 读取日志文件（记录 positions） | `local.file_match.targets` | `loki.process` / `loki.write` |
| `loki.process` | 解析时间/级别/标签、多行合并、过滤 | 日志接收端 | `loki.write` |
| `loki.write` | 写日志后端（Loki 或 O2） | 上游 | Loki / O2 |
| `discovery.http` | 从 center 拉 Prometheus HTTP SD | `center /metrics/targets` | `prometheus.scrape` |
| `prometheus.scrape` | 抓取各实例 `/metrics` | targets | `prometheus.remote_write` |
| `prometheus.receive_http` | 接收 remote write（push 兜底） | quanta（mode=1） | `prometheus.remote_write` |
| `prometheus.remote_write` | 写指标后端 | 上游 | Prometheus / O2 |
| `otelcol.receiver.zipkin` | 接收 zipkin（PB/JSON） | quanta（`QUANTA_CHAIN_*_URL`） | `otelcol.processor.batch`（或 tail_sampling） |
| `otelcol.processor.batch` | 攒批发送，降低后端小请求压力 | 上游 | exporter / tail_sampling |
| `otelcol.processor.tail_sampling`（可选，未启用） | 按整条 trace 决策采样 | batch 前/后 | exporter |
| `otelcol.exporter.otlphttp` / `otlp` | 以 OTLP 写后端 | 上游 | Tempo / O2 |

**部署与运维建议**

- 每台宿主机（或 K8s DaemonSet / sidecar）部署一份 Alloy；多实例无状态横向扩展（启用 tail_sampling 时按 `trace_id` 做一致性路由的例外见 §5.4）。
- 日志采集的 positions 持久化到本地磁盘，避免重启重复采集；日志文件轮转/删除依赖组件自动检测。
- 修改后端仅改 Alloy 中 `loki.write` / `prometheus.remote_write` / `otelcol.exporter.*` 的目标地址，无需重启/改业务。
- Alloy 自身 UI / 自监控（默认 UI 端口 12345，可被 `prometheus.scrape` 采集）；配置变动先在测试环境验证（`discovery.http`、zipkin receiver 等组件对无效配置会报 unhealthy）。
- 建议逐信号开启（先指标 → 再链路 → 再日志），便于隔离排障。

**配置骨架**（组件名与参数以实际 Alloy 版本为准）：

```alloy
// 1) 日志：文件采集 → Loki / O2
local.file_match "quanta_logs" {
  path_targets = [{ __path__ = "/var/quanta/logs/*/*.log" }]
}
loki.source.file "quanta_logs" {
  targets    = local.file_match.quanta_logs.targets
  forward_to = [loki.write.default.receiver]
}
// 可选：解析行内时间/级别、按 level 过滤、多行合并
// loki.process "quanta_logs" { ... }
loki.write "default" {
  endpoint { url = "http://loki:3100/loki/api/v1/push" }   // O2 时改为 O2 的 Loki 兼容入口（按版本确认）
}

// 2) 指标（pull 为主）：center SD → scrape → remote_write（完整片段见 §4.7）
//    若用 push 兜底：
prometheus.receive_http "quanta_push" {
  http {
    listen_address = "0.0.0.0"
    listen_port    = 9999
  }
  forward_to = [prometheus.remote_write.default.receiver]
}
//    quanta: QUANTA_METRIC_MODE=1
//            QUANTA_PROMETHEUS_URL=http://<alloy>:9999/api/v1/metrics/write

// 3) 链路：zipkin → OTLP → Tempo / O2
otelcol.receiver.zipkin "quanta" {
  endpoint = "0.0.0.0:9411"                  // 默认即 0.0.0.0:9411
  output {
    traces = [otelcol.processor.batch.default.input]
  }
}
otelcol.processor.batch "default" {
  output {
    traces = [otelcol.exporter.otlphttp.tempo.input]
  }
}
otelcol.exporter.otlphttp "tempo" {
  client {
    endpoint = "http://tempo:4318"           // OTLP HTTP：exporter 自动追加 /v1/traces
  }
}
```

> 注意：`prometheus.receive_http` 的接收路径是 `/api/v1/metrics/write`（不是 Prometheus 的 `/api/v1/write`）；quanta 推送到 Alloy 时 `QUANTA_PROMETHEUS_URL` 必须带完整路径。


### 6.3 Loki（日志后端）

- **定位**：日志存储 + LogQL 查询；只存日志，不存指标/链路。
- **数据流**：quanta 日志文件 → Alloy `local.file_match` + `loki.source.file` + `loki.process` → `loki.write` → Loki；直推 `QUANTA_LOKI_URL` → `/loki/api/v1/push` 仅作应急兜底（见 §3.3），二者不要同时开。
- **默认端口/路径**：HTTP `3100`；写入 `POST /loki/api/v1/push`；查询 `GET /loki/api/v1/query_range`（Grafana Loki 数据源自动使用）。
- **标签**：建议从路径/文件名生成 `service`、`index`/`instance`，从行内解析 `level`；公共维度（`cluster`/`region`/`env`）通过 Alloy `loki.process` 的 static labels 附加。
- **查询示例**（LogQL）：
  ```logql
  {service="lobby"} |= "error"
  {service="lobby", level="ERROR"} |~ "timeout|failed"
  {service="lobby"} |= "T-0ff3327e0000041f0ff3327e0000041f"   # 按 trace_id 关联链路
  ```
- **成本控制**：通过 `QUANTA_LOG_LVL` 控制业务日志级别，Alloy 侧 `loki.process` 可丢弃 DEBUG/低价值日志；Loki 侧按保留策略/分片配置 retention。
- **注意**：日志行内 `[T-<trace_id>]` 与链路 `trace_id` 一致，可直接从日志下钻到 Tempo/O2 的同一条 trace；多行堆栈需 `loki.process` 的 multiline stage 合并。

### 6.4 Prometheus（指标后端）

- **定位**：指标 TSDB + PromQL；告警由 Rule + Alertmanager（可选）承担。
- **数据流**：
  - 推荐（pull）：center `GET /metrics/targets` → Alloy `discovery.http` → `prometheus.scrape` → `prometheus.remote_write` → Prometheus `POST /api/v1/write`。
  - 兜底（push）：quanta `QUANTA_METRIC_MODE=1` → `QUANTA_PROMETHEUS_URL`（`http://<alloy>:9999/api/v1/metrics/write`）→ Alloy `prometheus.receive_http` → `prometheus.remote_write` → Prometheus。
  - 简单环境也可不经 Alloy：Prometheus `scrape_configs` 直接写各实例 `host:9101`（或 `file_sd_configs` 读取由 center SD 生成的 targets 文件）。
- **前提/端口**：`9090`；作为 remote write 接收端时必须开启 `--web.enable-remote-write-receiver`，路径 `/api/v1/write`，默认无认证（可加反向代理/Basic）。
- **存储**：本地 TSDB，`--storage.tsdb.retention.time` 控制保留；长期存储/多副本可接 Thanos/Mimir（可选）。
- **常用查询**：
  ```promql
  sum by (service) (rate(traffic_bytes_total[1m]))
  sum by (process) (ccu)
  max_over_time(sum(ccu)[1d])          # 滑动日峰值（见 §4.9）
  ```
- **Prometheus 3.x 补充**：支持 OTLP 指标接收（`--web.enable-otlp-receiver`），如未来接入 OTLP 可开启；当前 quanta 通过 remote write/pull 接入即可。
- **注意**：`instance` 由 scrape target 注入；quanta 公共标签不再带 `instance`（§4.2）。同一存储不要同时接受 quanta push 和 Alloy 对同一实例的 pull，避免重复序列/重复计数。

### 6.5 Tempo（链路后端）

- **定位**：trace 存储 + 查询（Grafana Tempo 数据源）；**不直接接收 zipkin**，由 Alloy `otelcol.receiver.zipkin` 转 OTLP 后写入。
- **数据流**：quanta → `QUANTA_CHAIN_JS_URL`/`QUANTA_CHAIN_PB_URL`（Alloy zipkin `9411`）→ `otelcol.receiver.zipkin` → `otelcol.processor.batch` → `otelcol.exporter.otlphttp`（`http://tempo:4318`，自动追加 `/v1/traces`）或 `otelcol.exporter.otlp`（gRPC `4317`）→ Tempo。
- **端口**：OTLP gRPC `4317`、OTLP HTTP `4318`（Grafana 查询 Tempo 走其 HTTP API/数据源）。
- **部署要点**：Tempo 需要块存储（本地盘/对象存储 S3/GCS 等，按部署方式配置）；单条大 trace 有行宽限制；数据保留由后端配置。
- **TraceQL 查询示例**：
  ```traceql
  { status = error }
  { duration > 2s }
  ```
  跨进程各段 span 只要 `trace_id` 相同、`parent_id` 关系完整，Tempo 查询时自动拼整棵树（§5.2）。
- **关联**：Grafana 中 Tempo 数据源 + Loki 数据源配合，可用 trace_id 做日志↔链路跳转（quanta 的 `[T-<trace_id>]`）。

### 6.6 OpenObserve（O2，一体化后端）

- **定位**：用一套服务/后端承载 **logs + metrics + traces**，自带 Web UI、SQL 日志查询、PromQL 指标查询与 trace 查看；适合快速落地、中小规模或替换 Loki+Prometheus+Tempo 组合。
- **部署形态**：单二进制/容器（或云服务）；自托管默认 HTTP `5080`、gRPC `5081`；数据默认本地盘，可配对象存储；组织（org）多租户路径 `/api/<org>/...`。
- **认证**：`Authorization: Basic base64(<email>:<password>)`（或使用 O2 的 token；以实际版本/部署为准）。quanta push 指标用 `QUANTA_PROMETHEUS_USER`/`QUANTA_PROMETHEUS_PASSWD` 自动生成 Basic。
- **各信号入口与 quanta 对应关系**：

  | 信号 | O2 入口（默认 5080） | quanta / Alloy 对接 |
  | --- | --- | --- |
  | 日志 | OTLP logs：`POST /api/<org>/v1/logs`；Loki 兼容入口按 O2 版本文档（Alloy `loki.write`） | 推荐 Alloy `loki.write`（带 Basic）→ O2；或 Alloy `otelcol.exporter.otlphttp` 的 logs 管线；直推 `QUANTA_LOKI_URL` 仅应急 |
  | 指标 | Prometheus remote write：`POST /api/<org>/prometheus/api/v1/write`；OTLP metrics：`POST /api/<org>/v1/metrics` | push：`QUANTA_METRIC_MODE=1` + `QUANTA_PROMETHEUS_URL=http://<o2>:5080/api/<org>/prometheus/api/v1/write` + `QUANTA_PROMETHEUS_USER/PASSWD`；pull：Alloy `prometheus.remote_write` 指向同一 URL（`basic_auth`） |
  | 链路 | OTLP HTTP：`POST /api/<org>/v1/traces`（5080）；gRPC：`5081` | quanta 仍推 Alloy zipkin；Alloy `otelcol.exporter.otlphttp { client { endpoint = "http://<o2>:5080/api/<org>" } }` 并配置 `Authorization` 头（exporter 自动追加 `/v1/traces`）；或 `otelcol.exporter.otlp` 指向 `5081` |

- **查询**：
  - 日志：O2 UI SQL 查询（按 stream/字段过滤）；示例（示意，字段按实际）：
    ```sql
    SELECT * FROM "lobby" WHERE level = 'error' LIMIT 100
    ```
  - 指标：O2 中每个指标在独立 metric stream，UI 支持 PromQL 查询（与 Prometheus 数据同源口径）。
  - 链路：Traces UI 按 trace_id / 服务 / 耗时检索；trace 详情查看整棵树（多进程分段到达无影响）。
- **O2 对接要点**：
  - stdout/ingest 的 `stream-name` 头可控制 logs/traces 落到哪个 stream（Alloy OTLP exporter 的 headers 里配置）；
  - 单机 O2 适合作为本地/测试或中小规模生产；大规模需按 O2 部署文档做集群/对象存储；
  - O2 保留策略按 stream 配置，避免日志/指标无界增长。
  - O2 的 PromQL 兼容度、Loki 兼容入口路径随版本演进，接入前以所用版本文档为准。

### 6.7 后端组合选型

| 方案 | 组合 | 优点 | 代价 / 适用 |
| --- | --- | --- | --- |
| A 经典三件套 | Alloy + Prometheus + Loki + Tempo（Grafana 统一展示） | 各组件职责清晰、可独立扩缩/保留策略、生态成熟 | 需要维护多套后端；适合已有 Grafana/Prometheus 体系 |
| B 一体化（O2） | Alloy + OpenObserve | 单后端覆盖日志/指标/链路，部署与查询入口统一，SQL 友好 | 超大规模需 O2 集群/对象存储；PromQL 兼容度按版本评估；适合中小规模/快速落地 |
| C 混合/迁移 | 指标留 Prometheus，日志/链路进 O2（或反之） | 复用现有投资、平滑迁移 | 存在两套查询入口（Grafana 配多云数据源） |

**共同的 quanta 侧约定不变**：日志写文件、指标 pull（或 push 到 Alloy）、链路 zipkin 推 Alloy；切换/新增后端只改 Alloy 的 exporter/remote_write 配置，不动业务代码。`QUANTA_METRIC_MODE=1` 的直推 O2 路径也支持，但优先建议经 Alloy（可叠加批处理、重试、后续多后端分发）。

### 6.8 端口 / 端点速查

| 组件 | 默认端口 | 入口/路径 | 认证 | 相关配置 |
| --- | --- | --- | --- | --- |
| quanta 指标（pull） | `9101`（+`QUANTA_PORT-1` 偏移） | `GET /metrics` | 无（仅内网） | `QUANTA_METRIC_MODE=2`、`QUANTA_METRIC_ADDR`、`QUANTA_METRIC_ADVERTISE` |
| center 服务发现 | `10301`（`QUANTA_GM_HTTP`，`INCR`） | `GET /metrics/targets` | 无（仅内网） | Alloy `discovery.http` |
| Alloy zipkin receiver | `9411`（默认） | `POST /api/v2/spans`（zipkin 协议） | 无（可加 `otelcol.auth`） | `QUANTA_CHAIN_JS_URL` / `QUANTA_CHAIN_PB_URL` |
| Alloy `prometheus.receive_http` | 自定义（示例 `9999`） | `POST /api/v1/metrics/write` | 无（仅内网） | `QUANTA_METRIC_MODE=1` + `QUANTA_PROMETHEUS_URL` |
| Prometheus | `9090` | `POST /api/v1/write`（需 `--web.enable-remote-write-receiver`） | 默认无 / 反代 Basic | 由 Alloy `prometheus.remote_write` 写入 |
| Loki | `3100` | `POST /loki/api/v1/push` | 可选 Basic | Alloy `loki.write`；`QUANTA_LOKI_URL` 仅应急 |
| Tempo | `4317`(gRPC) / `4318`(HTTP) | OTLP `/v1/traces`（HTTP；exporter 自动追加） | 可选 TLS | 由 Alloy `otelcol.exporter.otlp*` 写入 |
| OpenObserve（O2） | `5080`(HTTP) / `5081`(gRPC) | `/api/<org>/v1/{logs,metrics,traces}`、`/api/<org>/prometheus/api/v1/write` | Basic（email:password / token） | push：`QUANTA_PROMETHEUS_URL` + `USER/PASSWD`；其余经 Alloy |
| Grafana | `3000`（默认） | Web UI | 按部署 | 配置 Prometheus / Loki / Tempo / O2 数据源 |
| Jaeger（可选直连） | `16686`(UI) / `9411`(zipkin 接收) | zipkin / OTLP | 可选 | 可让 quanta 直接推 zipkin（不经 Alloy）；生产推荐统一走 Alloy |

---

## 7. 方案与评估


### 7.1 是否需要自研 OTLP push 客户端

**结论：现阶段不需要。** Alloy 已是 OTel Collector 发行版，承担日志/指标/链路的接收、转换、批量、重试与转发；自研 OTLP 只是把三种输出换成一种，运维上 Alloy 仍在，反而增加协议栈维护成本。

- 仅当出现以下需求才考虑：① 产品要求 quanta 直连外部 OTLP 端点（无本地 collector）；② 需要 Prometheus 无法表达的能力（exemplar / native histogram / delta temporality / resource 语义 / OTLP partial success）；③ 对外提供统一可观测 SDK 出口。
- 若要做：先做 **OTLP/HTTP**（protobuf + gzip，复用 `http_client`，Alloy 用 `otelcol.receiver.otlp` 4318），不要先做 OTLP/gRPC。
- 现有基础盘点：`luapb`（proto3 描述符加载与编解码，支持嵌套/repeated/map/oneof/bytes/fixed64/枚举）、`http_client`（HTTP/1.1 + TLS）、`socketh2`/`grpc_client`（HTTP/2、gRPC 帧、TLS）、`luazip`（gzip/zlib/snappy）、`luatls`（TLS/base64）、`ljson`。
- 若自研 OTLP 仍需补齐：OTLP proto 定义与 descriptor 生成；Resource/Scope/Metric 语义映射（Sum CUMULATIVE+monotonic / Gauge、纳秒时间戳与 `start_time_unix_nano`、KeyValue/AnyValue、oneof 数值）；标准 gRPC 适配（现有 gRPC 依赖自定义 `x-grpc-input/x-grpc-output` 头，需改为显式消息类型，并处理 trailers / `grpc-status` / 压缩标志位）；认证与 TLS；批量、重试、队列与单测（oneof/fixed64 roundtrip）。

### 7.2 日志/指标/链路职责划分（约定）

- 日志：quanta 只写文件 + 可选 webhook 告警；采集由 Alloy 负责；`QUANTA_LOKI_URL` 仅应急/调试。
- 指标：pull 为主，Alloy 抓取并按标签汇总；push 保留给无法入站的网络环境。
- 链路：zipkin 推 Alloy，Alloy 转 Tempo/O2；异步批量由 quanta 完成（§5.3），跨进程分段发送无需额外处理。

---

## 8. 测试与验证

### 8.1 单元测试（`server/test/feature/`）

| 用例名 | 文件 | 覆盖 |
| --- | --- | --- |
| `metric` | `metric_test.lua` | 公共标签、协议流量累计、通用指标 API、事件通道、快照排序、文本渲染与转义、pull HTTP、push remote write 编解码 E2E |
| `metric_sd` | `metric_sd_test.lua` | HTTP SD 分组、过滤未暴露 metrics 的节点、去重、排序、JSON 数组（空为 `[]`） |
| `trace_batch` | `trace_batch_test.lua` | 嵌套 span 同批导出、traceId/parent 关系、tags/annotations/duration、Span/Chain 对象复用、配置恢复 |

运行方式：`server/test.lua` 中 `local MODULE_TEST_CASE = { name = "<用例名>", enable = true }`（无该配置时按 `ALL_TEST_CASES` 全量），然后：

```bash
cd bin
./quanta.exe config/test.conf          # Windows
./test.sh                              # Linux / 全量
```

### 8.2 手工验证

```bash
# 1) pull 模式：暴露 /metrics（命令行参数横线写为下划线 → QUANTA_METRIC_MODE）
./quanta.exe config/test.conf --index=1 --port=1 --metric_mode=2
curl -s http://127.0.0.1:9101/metrics | head

# 2) 服务发现：先启 center（10201/10301），再启带 pull 的节点（注册中心见 QUANTA_DISCOVER_ADDR）
./quanta.exe config/center.conf
./quanta.exe config/test.conf --index=1 --port=1 --metric_mode=2 --discover=1 --router=0
curl -s http://127.0.0.1:10301/metrics/targets
# => [{"labels":{"service":"test","cluster":"1","region":"1"},"targets":["127.0.0.1:9101"]}]
```

### 8.3 依赖产物

- push 模式需要 `bin/proto/prometheus.pb`：`cd proto && protoc.exe --descriptor_set_out=../bin/proto/prometheus.pb prometheus/prometheus.proto`（或执行 `proto/prometheus.bat`）。缺失时 push 自动禁用（ERROR 日志），pull 不受影响。
- 链路 zipkin PB 模式需要对应描述符已加载（当前生产以 `QUANTA_CHAIN_JS_URL` JSON 模式为主）。

---

## 9. 已知限制与注意

1. `QUANTA_METRIC_MODE` 三态互斥（关闭 / push / pull），不能同时 push+pull；需要双发请使用两个独立实例或改造输出调度。
2. `/metrics` 与 `/metrics/targets` 均无鉴权，只应暴露在内网/运维网段。
3. push 失败会在下个 5s 周期重试（`dirty` 保持）；链路导出失败默认丢弃（仅日志限频）。
4. 链路对象池的容量按需增长、不设上限；业务侧必须保证 `local span<close>` 成对使用，跨协程传递用 `extract_trace` 并显式 `resume_trace`/`fork`。
5. 多线程（`QUANTA_THREAD=1`）下各 Lua VM 独立维护指标采集/链路导出器与批量队列；汇总在 Alloy/后端完成。
6. 热更：`Metric:upgrade()` 负责旧 singleton 字段迁移；链路链/跨对象池随脚本热更会重建（旧在途批次按旧配置完成发送）。

---


## 10. 文件引用

| 文件 | 说明 |
| --- | --- |
| `script/kernel.lua` | 按 `QUANTA_METRIC_MODE > 0` 加载 `feature/metric.lua` |
| `script/feature/metric.lua` | 指标采集核心（指标、事件、快照、模式选择、DAU/CCU 预留、热更 upgrade） |
| `script/driver/prometheus.lua` | push 驱动（remote write、认证、失败重试与日志限频） |
| `script/driver/prometheus_pull.lua` | pull 驱动（`/metrics`、文本渲染、advertise 计算） |
| `server/center/metric_sd.lua` | Prometheus HTTP SD 数据构建 |
| `server/center/center_mgr.lua` | `GET /metrics/targets` 端点注册（运维 HTTP） |
| `script/basic/service.lua` | `node_info.metrics` 字段说明（pull 模式由 metric 写入） |
| `script/basic/trace.lua` | `traceing` / `new_trace` / `bind_trace` / `extract_trace` / `resume_trace` / `trace_id` |
| `script/feature/span.lua` | Span 池化与数据固化 |
| `script/feature/chain.lua` | Chain 池化、生命周期（`end_trace` / `output` / `release`） |
| `script/feature/trace_exporter.lua` | 链路异步批量导出（双缓冲、阈值/定时、失败处理） |
| `script/basic/logger.lua` | 日志封装、级别过滤、monitor 回调、Loki 直推开关 |
| `script/driver/loki.lua` | 日志/协议消息直推 Loki |
| `script/driver/webhook.lua` | 企业微信 / 钉钉 / 飞书告警 |
| `extend/lualog/lualog/logger.cpp` | 日志文件命名、滚动、行格式（`[T-<trace_id>]`） |
| `bin/config/template/share.conf`、`bin/config/environ/quanta.conf` | 可观测性相关环境变量模板与示例 |
| `server/test/feature/metric_test.lua`、`metric_sd_test.lua`、`trace_batch_test.lua` | 对应测试用例 |
