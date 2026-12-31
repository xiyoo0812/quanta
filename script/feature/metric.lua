--metric.lua
--指标采集核心
--1. 采集网络协议流量与消息数量（rpc / protobuf tcp）
--2. 提供通用计数器 / 仪表盘接口与事件上报通道（业务自定义指标）
--   注：DAU / CCU 已有专用链路（lobby/online_reporter.lua -> center/dau_mgr.lua），
--       不再走本模块的通用事件通道，避免出现两套口径
--3. 采集采用中心化模式：各进程只做本地采集并周期上报给 center，由 center 汇总后统一对外输出
--   - 好处：后端只需抓取 center 一个端点，采集端口不再随进程数量膨胀，便于部署与配置
--   - 输出模式由 QUANTA_METRIC_MODE 控制（0=关闭 1=push 2=pull）：
--     - push：center 每 5s 推送 Prometheus remote write 快照（QUANTA_PROMETHEUS_URL）
--     - pull：center 暴露文本格式指标（复用运维HTTP端口，或 QUANTA_METRIC_ADDR 独立端口）
--   多实例通过公共标签 cluster/region/service/process 供后端汇总

local tostring      = tostring
local tconcat       = table.concat
local tsort         = table.sort
local sformat       = string.format
local math_random   = math.random

local log_err       = logger.err
local log_debug     = logger.debug
local log_info      = logger.info

local event_mgr     = quanta.get("event_mgr")
local update_mgr    = quanta.get("update_mgr")
local timer_mgr     = quanta.get("timer_mgr")
local protobuf_mgr  = quanta.get("protobuf_mgr")

local MetricFormat  = import("feature/metric_format.lua")

local HOST_IP       = environ.get("QUANTA_HOST_IP")
--指标模式：0=关闭 1=push 2=pull（输出统一由 center 负责）
local METRIC_MODE   = environ.number("QUANTA_METRIC_MODE", 0)
local MODE_OFF      = 0
--上报/汇总周期(秒)
local METRIC_INTERVAL = environ.number("QUANTA_METRIC_INTERVAL", 5)
--失败日志最小间隔(秒)，避免中心不可达时刷屏
local LOG_INTERVAL_S = 60
--上报协议名
local RPC_METRIC_REPORT = "rpc_metric_report"
--模块版本：热更时用于识别旧结构并迁移
local METRIC_VERSION    = 2

local METRIC_TRAFFIC_BYTES = "traffic_bytes_total"
local METRIC_TRAFFIC_COUNT = "traffic_count_total"

local Metric = singleton()
local prop = property(Metric)
prop:reader("host", nil)            --host
prop:reader("labels", {})           --公共标签
prop:reader("traffics", {})         --traffics[type][protocol] = { bytes, count }
prop:reader("counters", {})         --counters[name][series_key] = { labels, value }
prop:reader("gauges", {})           --gauges[name][series_key] = { labels, value }
prop:reader("dirty", false)         --自上次上报后是否有指标变化
prop:reader("reported", {})         --已上报的counter值(用于变化检测)
prop:reader("boot_id", nil)         --进程启动标识(center据此识别节点重启)
prop:reader("is_center", false)     --是否为汇总端(center进程)
prop:reader("err_time", nil)        --上次错误日志时间
prop:reader("timer_id", nil)        --上报定时器
prop:reader("version", 0)           --模块版本(热更迁移用)

function Metric:__init()
    self.host = luabus.host() or HOST_IP
    --公共标签：所有指标统一携带，便于多点采集后按维度汇总
    self.labels = self:build_base_labels()
    --进程启动标识：center 侧据此识别节点重启并重置累计值
    self.boot_id = sformat("%s_%d_%d", quanta.name, quanta.now_ms, math_random(1, 0x7fffffff))
    --center 进程为汇总端，其余进程为上报端
    self.is_center = quanta.service_name == "center"
    --添加协议监听
    event_mgr:listen_trigger(self, "on_recv_rpc_message")
    event_mgr:listen_trigger(self, "on_send_rpc_message")
    event_mgr:listen_trigger(self, "on_recv_tcp_message")
    event_mgr:listen_trigger(self, "on_send_tcp_message")
    --通用指标事件通道（业务通过事件触发器上报指标，无需依赖本模块）
    event_mgr:listen_trigger(self, "on_metric_event")
    --center 连接断开：重置上报基线，重连后全量补报
    event_mgr:listen_trigger(self, "on_center_disconnected")
    --初始化输出驱动
    self:init_output()
    log_debug("[Metric][init] metric startup! host:{} name:{} mode:{}", self.host, quanta.name, METRIC_MODE)
end

--构建公共标签（instance 由抓取端/后端注入，这里不设置，避免与 Prometheus target 的 instance 冲突）
function Metric:build_base_labels()
    return {
        { "host", self.host },
        { "service", quanta.service_name },
        { "process", quanta.name },
        { "cluster", tostring(quanta.cluster) },
        { "region", tostring(quanta.region) },
        { "env", tostring(quanta.env) },
    }
end

--热更兼容：singleton 不会重新执行 __init，这里补齐/迁移新增字段
function Metric:upgrade()
    local legacy = not self.labels
    if legacy or #self.labels == 0 then
        self.labels = self:build_base_labels()
    end
    self.traffics = self.traffics or {}
    self.counters = self.counters or {}
    self.gauges = self.gauges or {}
    self.reported = self.reported or {}
    self.dirty = self.dirty or false
    if not self.boot_id then
        self.boot_id = sformat("%s_%d_%d", quanta.name, quanta.now_ms, math_random(1, 0x7fffffff))
    end
    if self.is_center == nil then
        self.is_center = quanta.service_name == "center"
    end
    --版本迁移：旧版本由 update_mgr 调度且本地直接输出，现改为独立定时器上报
    if (self.version or 0) < METRIC_VERSION then
        update_mgr:detach_second5(self)
        self.version = METRIC_VERSION
        self.reported = {}
        --旧版本的本地 pull 驱动不再使用，释放其监听端口
        if self.puller then
            local server = self.puller:get_server()
            if server then
                server:on_quit()
            end
            self.puller = nil
        end
        self.pusher = nil
        self:init_output()
    end
end

--初始化输出驱动
--中心化采集：节点只上报，center 汇总后统一输出（输出由 center/metric_mgr.lua 接管）
function Metric:init_output()
    if METRIC_MODE == MODE_OFF then
        return
    end
    if self.is_center then
        log_info("[Metric][init_output] center aggregate mode, mode:{}", METRIC_MODE)
        return
    end
    if self.timer_id then
        return
    end
    --上报端：周期向 center 上报本地指标
    local interval = METRIC_INTERVAL > 0 and METRIC_INTERVAL or 5
    self.timer_id = timer_mgr:loop(interval * 1000, function()
        self:on_second5()
    end)
    log_info("[Metric][init_output] report mode, interval:{}s", interval)
end

--协议接收
function Metric:on_recv_rpc_message(rpc, recv_len)
    self:collect_traffic("rpc_recv", rpc, recv_len)
end

--协议发送
function Metric:on_send_rpc_message(rpc, send_len)
    self:collect_traffic("rpc_send", rpc, send_len)
end

--协议接收
function Metric:on_recv_tcp_message(message)
    local _, cmd_name = protobuf_mgr:msg_id(message.cmd_id)
    self:collect_traffic("pb_recv", cmd_name or tostring(message.cmd_id), message.len)
end

--协议发送
function Metric:on_send_tcp_message(cmd_id, body, send_len)
    local _, cmd_name = protobuf_mgr:msg_id(cmd_id)
    self:collect_traffic("pb_send", cmd_name or tostring(cmd_id), send_len)
end

--收集传输数据
function Metric:collect_traffic(type, event, bytes)
    self.dirty = true
    local events = self.traffics[type]
    if not events then
        events = {}
        self.traffics[type] = events
    end
    local metric = events[event]
    if not metric then
        metric = { bytes = 0, count = 0 }
        events[event] = metric
    end
    metric.bytes = metric.bytes + bytes
    metric.count = metric.count + 1
end

--组合指标标签：公共标签 + 指标自定义标签
--返回：系列唯一键、按标签名排序的标签数组
function Metric:compose_labels(labels)
    local merged = {}
    for i = 1, #self.labels do
        local kv = self.labels[i]
        merged[kv[1]] = kv[2]
    end
    if labels then
        for k, v in pairs(labels) do
            merged[k] = tostring(v)
        end
    end
    local names = {}
    for k in pairs(merged) do
        names[#names + 1] = k
    end
    tsort(names)
    local sorted, parts = {}, {}
    for i, k in ipairs(names) do
        local v = merged[k]
        sorted[i] = { k, v }
        parts[i] = k .. "=" .. v
    end
    return tconcat(parts, "\1"), sorted
end

--累加计数器（counter，单调递增）
function Metric:inc_counter(name, value, labels)
    self.dirty = true
    local series = self.counters[name]
    if not series then
        series = {}
        self.counters[name] = series
    end
    local key, larr = self:compose_labels(labels)
    local item = series[key]
    if item then
        item.value = item.value + value
    else
        series[key] = { labels = larr, value = value }
    end
end

--设置仪表盘（gauge，当前值）
function Metric:set_gauge(name, value, labels)
    self.dirty = true
    local series = self.gauges[name]
    if not series then
        series = {}
        self.gauges[name] = series
    end
    local key, larr = self:compose_labels(labels)
    local item = series[key]
    if item then
        item.value = value
    else
        series[key] = { labels = larr, value = value }
    end
end

--增减仪表盘（gauge，在当前值上累加 delta）
function Metric:add_gauge(name, delta, labels)
    self.dirty = true
    local series = self.gauges[name]
    if not series then
        series = {}
        self.gauges[name] = series
    end
    local key, larr = self:compose_labels(labels)
    local item = series[key]
    if item then
        item.value = item.value + delta
    else
        series[key] = { labels = larr, value = delta }
    end
end

--通用指标上报
--kind: counter(默认) / gauge / gauge_add
function Metric:report_event(name, value, labels, kind)
    if kind == "gauge" then
        self:set_gauge(name, value, labels)
    elseif kind == "gauge_add" then
        self:add_gauge(name, value, labels)
    else
        self:inc_counter(name, value, labels)
    end
end

--事件触发器入口：event_mgr:notify_trigger("on_metric_event", name, value, labels, kind)
function Metric:on_metric_event(name, value, labels, kind)
    self:report_event(name, value, labels, kind)
end

--组装单个样本
local function push_sample(samples, name, kind, labels, value)
    samples[#samples + 1] = {
        name = name,
        kind = kind,
        labels = labels,
        value = value,
    }
end

--生成指标快照：按指标名、标签排序，供 center 汇总输出使用
function Metric:snapshot()
    local samples = {}
    --网络协议流量与消息数量
    for type, events in pairs(self.traffics) do
        for protocol, traffic in pairs(events) do
            local _, larr = self:compose_labels({ type = type, protocol = protocol })
            push_sample(samples, METRIC_TRAFFIC_BYTES, "counter", larr, traffic.bytes)
            push_sample(samples, METRIC_TRAFFIC_COUNT, "counter", larr, traffic.count)
        end
    end
    --通用计数器
    for name, series in pairs(self.counters) do
        for _, item in pairs(series) do
            push_sample(samples, name, "counter", item.labels, item.value)
        end
    end
    --通用仪表盘
    for name, series in pairs(self.gauges) do
        for _, item in pairs(series) do
            push_sample(samples, name, "gauge", item.labels, item.value)
        end
    end
    return MetricFormat.sort_samples(samples)
end

----------------------------------------------------------------------
--中心化上报：节点 -> center
----------------------------------------------------------------------
--5秒周期上报入口（汇总端不参与上报，其输出由 center/metric_mgr.lua 负责）
function Metric:on_second5()
    if self.is_center then
        return
    end
    self:report_to_center()
end

--构造上报载荷
--结构：{ id = 节点id, boot = 启动标识, samples = { {name, kind, labels, value}, ... } }
--labels 为标签键（排序后的 "k=v" 以 \1 连接），由 center 解析还原为标签数组
function Metric:build_report()
    local samples = {}
    --网络协议流量与消息数量
    for type, events in pairs(self.traffics) do
        for protocol, traffic in pairs(events) do
            local key = self:compose_labels({ type = type, protocol = protocol })
            self:push_report(samples, METRIC_TRAFFIC_BYTES, "counter", key, traffic.bytes)
            self:push_report(samples, METRIC_TRAFFIC_COUNT, "counter", key, traffic.count)
        end
    end
    --通用计数器
    for name, series in pairs(self.counters) do
        for key, item in pairs(series) do
            self:push_report(samples, name, "counter", key, item.value)
        end
    end
    --通用仪表盘（gauge 每次全量上报，保证 center 侧为最新值）
    for name, series in pairs(self.gauges) do
        for key, item in pairs(series) do
            self:push_report(samples, name, "gauge", key, item.value)
        end
    end
    return { id = quanta.id, boot = self.boot_id, samples = samples }
end

--加入上报样本
--counter 仅在数值变化时上报（累计值语义，center 侧直接覆盖即可）
--gauge 每次全量上报（当前值语义，center 侧直接覆盖）
function Metric:push_report(samples, name, kind, key, value)
    if kind == "counter" then
        local sid = name .. "\1" .. key
        if self.reported[sid] == value then
            return
        end
    end
    samples[#samples + 1] = { name, kind, key, value }
end

--上报成功后更新基线（失败时保持基线不变，下个周期继续补报）
function Metric:mark_reported(payload)
    for _, sample in ipairs(payload.samples) do
        if sample[2] == "counter" then
            self.reported[sample[1] .. "\1" .. sample[3]] = sample[4]
        end
    end
    self.dirty = false
end

--向 center 上报本地指标
function Metric:report_to_center()
    local agent = quanta.center_agent
    if not agent then
        self:log_report_error("center agent not ready(discover disabled)")
        return false
    end
    local payload = self:build_report()
    if not payload or #payload.samples == 0 then
        return true
    end
    local ok = agent:send_center(RPC_METRIC_REPORT, payload)
    if ok then
        self:mark_reported(payload)
    else
        self:log_report_error("send failed")
    end
    return ok
end

--center 连接断开：重置上报基线，重连后全量补报
function Metric:on_center_disconnected()
    self.reported = {}
    self.dirty = true
end

--上报失败日志（限频）
function Metric:log_report_error(reason)
    local now = quanta.now
    if not self.err_time or now - self.err_time >= LOG_INTERVAL_S then
        self.err_time = now
        log_err("[Metric][report] report to center failed: {}", reason)
    end
end

local metric = Metric()
--兼容热更
metric:upgrade()
quanta.metric = metric

return Metric
