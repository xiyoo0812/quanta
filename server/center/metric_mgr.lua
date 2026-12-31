--metric_mgr.lua
--center 侧指标管理器：汇总各节点上报的指标，对外统一输出
--输出方式（QUANTA_METRIC_MODE）：
--  - pull(2)：center 暴露 Prometheus 文本指标（GET /metrics）
--      默认复用运维HTTP端口(QUANTA_GM_HTTP)，无需额外端口配置；
--      配置 QUANTA_METRIC_ADDR 时使用独立指标端口
--  - push(1)：center 周期推送 Prometheus remote write 快照（QUANTA_PROMETHEUS_URL）
--各业务进程只负责本地采集并周期上报（rpc_metric_report），后端只需抓取 center 一个端点

local PrometheusPull = import("driver/prometheus_pull.lua")
local MetricStore    = import("center/metric_store.lua")
local MetricFormat   = import("feature/metric_format.lua")

local log_err       = logger.err
local log_info      = logger.info
local log_debug     = logger.debug

local event_mgr     = quanta.get("event_mgr")
local timer_mgr     = quanta.get("timer_mgr")

local METRIC_MODE   = environ.number("QUANTA_METRIC_MODE", 0)
local MODE_OFF      = 0
local MODE_PUSH     = 1
local MODE_PULL     = 2
--汇总/推送周期(秒)
local METRIC_INTERVAL = environ.number("QUANTA_METRIC_INTERVAL", 5)
local CONTENT_TYPE  = "text/plain; version=0.0.4; charset=utf-8"

local MetricMgr = singleton()
local prop = property(MetricMgr)
prop:reader("store", {})         --各节点指标存储
prop:reader("puller", nil)       --pull 输出驱动(独立端口模式)
prop:reader("pusher", nil)       --push 输出驱动
prop:reader("advertise", nil)    --对外公告的指标端点
prop:reader("timer_id", nil)     --推送定时器

function MetricMgr:__init()
    self.store = MetricStore.new()
    --接收各节点上报的指标
    event_mgr:listen_event(self, "rpc_metric_report")
    --节点下线时清理其指标
    event_mgr:listen_trigger(self, "on_service_node_closed")
    --初始化输出驱动
    self:init_output()
    log_info("[MetricMgr][init] metric aggregate startup! mode:{}", METRIC_MODE)
end

--初始化输出驱动
function MetricMgr:init_output()
    if METRIC_MODE == MODE_OFF then
        return
    end
    if METRIC_MODE == MODE_PULL then
        self:enable_pull()
    elseif METRIC_MODE == MODE_PUSH then
        self:enable_push()
    end
end

--pull 模式：暴露 /metrics
function MetricMgr:enable_pull()
    local addr = environ.get("QUANTA_METRIC_ADDR")
    if addr then
        --配置了独立指标端口
        self.puller = PrometheusPull(self, addr)
        self.advertise = self.puller:get_advertise()
    else
        --默认复用运维HTTP端口（center 唯一需要暴露的端口）
        local center_mgr = quanta.center_mgr
        if not center_mgr then
            log_err("[MetricMgr][enable_pull] center_mgr not ready!")
            return
        end
        center_mgr:register_get("/metrics", "on_metrics", self)
        local ip, port = center_mgr:get_gm_addr()
        self.advertise = environ.get("QUANTA_METRIC_CENTER_ADVERTISE") or PrometheusPull.make_host_port(ip, port)
    end
    log_info("[MetricMgr][enable_pull] pull mode enabled, advertise:{}", self.advertise)
end

--push 模式：周期推送聚合快照
function MetricMgr:enable_push()
    local Prometheus = import("driver/prometheus.lua")
    local pusher = Prometheus()
    if not pusher:get_prom_url() then
        log_err("[MetricMgr][enable_push] push mode unavailable, url:{}", environ.get("QUANTA_PROMETHEUS_URL"))
        return
    end
    self.pusher = pusher
    local interval = METRIC_INTERVAL > 0 and METRIC_INTERVAL or 5
    self.timer_id = timer_mgr:loop(interval * 1000, function()
        self:on_second5()
    end)
    log_info("[MetricMgr][enable_push] push mode enabled, url:{}, interval:{}s", pusher:get_prom_url(), interval)
end

--接收节点上报的指标
--即使未开启输出(mode=0)也接收, 便于排查采集链路
function MetricMgr:rpc_metric_report(session, payload)
    if not MetricStore.merge(self.store, payload) then
        log_err("[MetricMgr][rpc_metric_report] invalid payload!")
        return
    end
    log_debug("[MetricMgr][rpc_metric_report] node:{}, samples:{}", payload.id, #(payload.samples or {}))
end

--节点下线：清理其指标
function MetricMgr:on_service_node_closed(node)
    if node and node.id and MetricStore.remove(self.store, node.id) then
        log_info("[MetricMgr][on_service_node_closed] remove node:{} metrics!", node.id)
    end
end

--聚合快照：各节点上报指标 + center 自身指标 + 在线数据(DAU/CCU)
function MetricMgr:snapshot()
    local samples = MetricStore.snapshot(self.store)
    local metric = quanta.metric
    if metric then
        for _, sample in ipairs(metric:snapshot()) do
            samples[#samples + 1] = sample
        end
    end
    --在线数据(DAU/CCU): 由 dau_mgr 维护的二级缓存直接产出
    local dau_mgr = quanta.dau_mgr
    if dau_mgr then
        for _, sample in ipairs(dau_mgr:snapshot()) do
            samples[#samples + 1] = sample
        end
    end
    MetricFormat.sort_samples(samples)
    return samples
end

--GET /metrics（复用运维HTTP端口时使用）
function MetricMgr:on_metrics(url, body, params, headers)
    return PrometheusPull.render(self:snapshot()), { ["Content-Type"] = CONTENT_TYPE }
end

--push 模式：周期推送聚合快照
function MetricMgr:on_second5()
    if not self.pusher then
        return
    end
    local samples = self:snapshot()
    if #samples == 0 then
        return
    end
    self.pusher:push(samples)
end

--已上报节点数量
function MetricMgr:get_node_count()
    return MetricStore.count(self.store)
end

quanta.metric_mgr = MetricMgr()

return MetricMgr
