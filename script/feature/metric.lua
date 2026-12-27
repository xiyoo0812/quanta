--metric.lua
--指标采集核心
--1. 采集网络协议流量与消息数量（rpc / protobuf tcp）
--2. 提供通用计数器 / 仪表盘接口与事件上报通道（预留 dau / ccu 等业务事件）
--3. 输出模式由 QUANTA_METRIC_MODE 控制（0=关闭 1=push 2=pull）：
--   - push：每 5s 推送 Prometheus remote write 快照（QUANTA_PROMETHEUS_URL）
--   - pull：在 QUANTA_METRIC_ADDR/metrics（默认 0.0.0.0:9101）暴露文本格式指标，并把端点写入服务注册信息供 Alloy 自动发现
--   多实例通过公共标签 cluster/region/service/process 供后端汇总

local tostring      = tostring
local tconcat       = table.concat
local tsort         = table.sort

local log_err       = logger.err
local log_debug     = logger.debug
local log_info      = logger.info

local event_mgr     = quanta.get("event_mgr")
local update_mgr    = quanta.get("update_mgr")
local protobuf_mgr  = quanta.get("protobuf_mgr")

local HOST_IP       = environ.get("QUANTA_HOST_IP")
--指标模式：0=关闭 1=push 2=pull
local METRIC_MODE   = environ.number("QUANTA_METRIC_MODE", 0)
local MODE_PUSH     = 1
local MODE_PULL     = 2

local METRIC_TRAFFIC_BYTES = "traffic_bytes_total"
local METRIC_TRAFFIC_COUNT = "traffic_count_total"

local Metric = singleton()
local prop = property(Metric)
prop:reader("host", nil)            --host
prop:reader("labels", {})           --公共标签
prop:reader("traffics", {})         --traffics[type][protocol] = { bytes, count }
prop:reader("counters", {})         --counters[name][series_key] = { labels, value }
prop:reader("gauges", {})           --gauges[name][series_key] = { labels, value }
prop:reader("dirty", false)         --自上次推送后是否有指标变化
prop:reader("puller", nil)          --pull 输出驱动
prop:reader("pusher", nil)          --push 输出驱动

function Metric:__init()
    self.host = luabus.host() or HOST_IP
    --公共标签：所有指标统一携带，便于多点采集后按维度汇总
    self.labels = self:build_base_labels()
    --添加协议监听
    event_mgr:listen_trigger(self, "on_recv_rpc_message")
    event_mgr:listen_trigger(self, "on_send_rpc_message")
    event_mgr:listen_trigger(self, "on_recv_tcp_message")
    event_mgr:listen_trigger(self, "on_send_tcp_message")
    --通用指标事件通道（业务通过事件触发器上报指标，无需依赖本模块）
    event_mgr:listen_trigger(self, "on_metric_event")
    --预留：DAU / CCU 业务事件
    event_mgr:listen_trigger(self, "on_metric_dau")
    event_mgr:listen_trigger(self, "on_metric_ccu")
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
    if self.dirty == nil then
        self.dirty = next(self.traffics) ~= nil
    end
    if legacy and self.puller == nil and self.pusher == nil then
        self:init_output()
    end
end

--初始化输出驱动
function Metric:init_output()
    if METRIC_MODE == MODE_PULL then
        local PrometheusPull = import("driver/prometheus_pull.lua")
        self.puller = PrometheusPull(self)
        --把 metrics 端点写入服务注册信息，center 汇总为 HTTP SD 供 Alloy discovery.http 发现
        local advertise = self.puller:get_advertise()
        if quanta.node_info and advertise then
            quanta.node_info.metrics = advertise
        end
        log_info("[Metric][init_output] pull mode enabled, listen:{}, advertise:{}", self.puller:get_addr(), advertise)
    elseif METRIC_MODE == MODE_PUSH then
        local Prometheus = import("driver/prometheus.lua")
        local pusher = Prometheus()
        --协议缺失等导致驱动不可用时，不启动推送定时器
        if pusher:get_prom_url() then
            self.pusher = pusher
            update_mgr:attach_second5(self)
            log_info("[Metric][init_output] push mode enabled, url:{}", pusher:get_prom_url())
        else
            log_err("[Metric][init_output] push mode unavailable, url:{}", environ.get("QUANTA_PROMETHEUS_URL"))
        end
    end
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

--预留：DAU 事件
--业务在玩家当日首次活跃时触发一次（需业务侧保证同一玩家当日只计一次）
--event_mgr:notify_trigger("on_metric_dau", 1, { scope = "lobby" })
function Metric:on_metric_dau(delta, labels)
    self:add_gauge("dau", delta or 1, labels)
end

--预留：CCU 事件
--业务在玩家上线/下线时触发，delta 为 +1 / -1
--event_mgr:notify_trigger("on_metric_ccu", 1, { service = "lobby" })
function Metric:on_metric_ccu(delta, labels)
    self:add_gauge("ccu", delta or 0, labels)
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

--生成指标快照：按指标名、标签排序，供 push / pull 输出驱动使用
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
    tsort(samples, function(a, b)
        if a.name ~= b.name then
            return a.name < b.name
        end
        for i = 1, #a.labels do
            local la, lb = a.labels[i], b.labels[i]
            if la[1] ~= lb[1] then
                return la[1] < lb[1]
            end
            if la[2] ~= lb[2] then
                return la[2] < lb[2]
            end
        end
        return false
    end)
    return samples
end

--push 模式：定时推送快照
function Metric:on_second5()
    if self.pusher and self.dirty then
        if self.pusher:push(self:snapshot()) then
            self.dirty = false
        end
    end
end

local metric = Metric()
--兼容热更
metric:upgrade()
quanta.metric = metric

return Metric
