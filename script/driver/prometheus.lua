--prometheus.lua
--Prometheus 指标输出驱动（push / pull 按 QUANTA_METRIC_MODE 初始化）
--QUANTA_METRIC_MODE：
--  0=关闭
--  1=push：remote write（HTTP + snappy + protobuf）推送到 QUANTA_PROMETHEUS_URL
--  2=pull：暴露 Prometheus 文本格式指标（GET /metrics）
--    - 配置 QUANTA_METRIC_ADDR 时启动独立 HTTP 端口
--    - 未配置时由调用方复用已有 HTTP 端口，注册 on_metrics 处理
--远端兼容：Prometheus / OpenObserve 等支持 remote write 的服务
--push 认证配置（二选一，可选）：
--  QUANTA_PROMETHEUS_AUTH               直接作为 Authorization 头的值
--  QUANTA_PROMETHEUS_USER/PASSWD        自动拼装 Basic 认证（OpenObserve 常用）
require("luazip")

local sformat       = string.format
local tconcat       = table.concat
local log_err       = logger.err
local log_info      = logger.info
local log_debug     = logger.debug
local pb_encode     = protobuf.encode
local pb_loadfile   = protobuf.loadfile
local snappy_encode = zip.snappy_encode
local tnow_ms       = timer.now_ms
local saddr         = qstring.addr

local http_client   = quanta.http_client()
local HttpServer    = import("network/http_server.lua")

local INDUCE        = quanta.enum("PortMode", "INDUCE")

--失败日志最小间隔（秒），避免远端不可达时刷屏
local LOG_INTERVAL_S = 60

--输出模式（与 QUANTA_METRIC_MODE 一致）
local MODE_OFF      = 0
local MODE_PUSH     = 1
local MODE_PULL     = 2
local DEFAULT_MODE  = environ.number("QUANTA_METRIC_MODE", MODE_OFF)

local CONTENT_TYPE  = "text/plain; version=0.0.4; charset=utf-8"

local METRIC_HELP   = {
    traffic_bytes_total = "Total network traffic bytes by protocol.",
    traffic_count_total = "Total network message count by protocol.",
    dau                 = "Daily active users of the cluster (unique users logged in today).",
    ccu                 = "Current concurrent users of one lobby.",
    ccu_total           = "Current concurrent users of the whole cluster.",
}

--转义标签值（按 Prometheus 文本格式规范）
local function escape_label(value)
    return (value:gsub("\\", "\\\\"):gsub("\"", "\\\""):gsub("\n", "\\n"))
end

--格式化标签集合
local function format_labels(labels)
    local count = #labels
    if count == 0 then
        return ""
    end
    local parts = {}
    for i = 1, count do
        local kv = labels[i]
        parts[i] = sformat('%s="%s"', kv[1], escape_label(kv[2]))
    end
    return "{" .. tconcat(parts, ",") .. "}"
end

--格式化样本值
local function format_value(value)
    if math.type(value) == "integer" then
        return tostring(value)
    end
    if value % 1 == 0 and math.abs(value) < 1e15 then
        return sformat("%.0f", value)
    end
    return sformat("%.14g", value)
end

local Prometheus = class()
Prometheus.MODE_OFF = MODE_OFF
Prometheus.MODE_PUSH = MODE_PUSH
Prometheus.MODE_PULL = MODE_PULL

local prop = property(Prometheus)
prop:reader("metric", nil)          --指标源(需提供 snapshot()，pull 模式使用)
prop:reader("mode", MODE_OFF)       --输出模式(0=关闭 1=push 2=pull)
prop:reader("headers", {})          --push 请求头
prop:reader("prom_url", nil)        --push 远端地址
prop:reader("err_time", nil)        --push 上次错误日志时间
prop:reader("server", nil)          --pull 独立 HTTP 服务
prop:reader("addr", nil)            --pull 监听地址

--构造参数：
--  metric: 指标源(需提供 snapshot()，pull 模式使用，可为 nil)
--  mode:   输出模式，缺省读取 QUANTA_METRIC_MODE（0=关闭 1=push 2=pull）
--  addr:   pull 监听地址，缺省读取 QUANTA_METRIC_ADDR（为空时由调用方复用已有 HTTP 端口）
--  url:    push 远端地址，缺省读取 QUANTA_PROMETHEUS_URL
function Prometheus:__init(metric, mode, addr, url)
    self.metric = metric
    self.mode = mode or DEFAULT_MODE
    if self.mode == MODE_PULL then
        self:init_pull(addr)
    elseif self.mode == MODE_PUSH then
        self:init_push(url)
    end
end

----------------------------------------------------------------------
--pull 模式
----------------------------------------------------------------------
--初始化 pull：配置了独立端口时启动 HTTP 服务并注册 /metrics
--未配置独立端口时由调用方复用已有 HTTP 端口，注册 on_metrics 处理
function Prometheus:init_pull(addr)
    local listen_addr = addr or environ.get("QUANTA_METRIC_ADDR")
    if not listen_addr then
        log_debug("[Prometheus][init_pull] no listen addr, reuse caller http server")
        return
    end
    local ip, port = saddr(listen_addr)
    if not ip or not port then
        log_err("[Prometheus][init_pull] invalid listen addr:{}", listen_addr)
        return
    end
    local server = HttpServer()
    server:listen(ip, port, INDUCE)
    server:register_get("/metrics", "on_metrics", self)
    self.server = server
    self.addr = sformat("%s:%s", server:get_ip(), server:get_port())
    log_info("[Prometheus][init_pull] metrics listen:{}", self.addr)
end

--GET /metrics
function Prometheus:on_metrics(url, body, params, headers)
    local samples = self.metric and self.metric:snapshot() or {}
    return Prometheus.render(samples), { ["Content-Type"] = CONTENT_TYPE }
end

--将指标快照渲染为 Prometheus 文本格式（样本需按指标名、标签有序）
function Prometheus.render(samples)
    local count = #samples
    if count == 0 then
        return ""
    end
    local lines = {}
    local last_name
    for i = 1, count do
        local sample = samples[i]
        local name = sample.name
        if name ~= last_name then
            last_name = name
            local help = METRIC_HELP[name]
            if help then
                lines[#lines + 1] = sformat("# HELP %s %s", name, help)
            end
            lines[#lines + 1] = sformat("# TYPE %s %s", name, sample.kind)
        end
        lines[#lines + 1] = sformat("%s%s %s", name, format_labels(sample.labels), format_value(sample.value))
    end
    return tconcat(lines, "\n") .. "\n"
end

----------------------------------------------------------------------
--push 模式
----------------------------------------------------------------------
--初始化 push：加载协议与请求头（协议缺失时禁用推送，避免编码报错）
function Prometheus:init_push(url)
    self.prom_url = url or environ.get("QUANTA_PROMETHEUS_URL")
    if not self.prom_url then
        return
    end
    if not pb_loadfile("proto/prometheus.pb") then
        log_err("[Prometheus][init_push] load proto/prometheus.pb failed, push disabled!")
        self.prom_url = nil
        return
    end
    --设置请求头
    self.headers = {
        ["Content-Encoding"] = "snappy",
        ["Content-Type"] = "application/x-protobuf",
        ["X-Prometheus-Remote-Write-Version"] = "0.1.0",
    }
    local auth = self:build_auth()
    if auth then
        self.headers["Authorization"] = auth
    end
    log_debug("[Prometheus][init_push] prometheus url: {}", self.prom_url)
end

--构造认证头
function Prometheus:build_auth()
    local auth = environ.get("QUANTA_PROMETHEUS_AUTH")
    if auth then
        return auth
    end
    local user = environ.get("QUANTA_PROMETHEUS_USER")
    if user then
        local tls = require("luatls")
        local passwd = environ.get("QUANTA_PROMETHEUS_PASSWD", "")
        return "Basic " .. tls.b64_encode(sformat("%s:%s", user, passwd))
    end
end

--组装 remote write 标签（含 __name__，按名称排序）
function Prometheus:build_labels(sample)
    local labels = { { name = "__name__", value = sample.name } }
    for i = 1, #sample.labels do
        local kv = sample.labels[i]
        labels[#labels + 1] = { name = kv[1], value = kv[2] }
    end
    return labels
end

--推送指标快照（samples 来自 quanta.metric:snapshot() 或 center 聚合快照）
function Prometheus:push(samples)
    if not self.prom_url or not samples or #samples == 0 then
        return false
    end
    local timestamp = tnow_ms()
    local timeseries = {}
    for _, sample in ipairs(samples) do
        timeseries[#timeseries + 1] = {
            labels = self:build_labels(sample),
            samples = { { value = sample.value, timestamp = timestamp } },
        }
    end
    local pdata = pb_encode("prometheus.WriteRequest", { timeseries = timeseries })
    local body = snappy_encode(pdata)
    local ok, status = http_client:call_post(self.prom_url, body, self.headers)
    if not ok or (type(status) == "number" and status >= 300) then
        local now = quanta.now
        if not self.err_time or now - self.err_time >= LOG_INTERVAL_S then
            self.err_time = now
            log_err("[Prometheus][push] send failed, count:{}, status:{}, res:{}", #timeseries, status, ok)
        else
            log_debug("[Prometheus][push] send failed, count:{}, status:{}, res:{}", #timeseries, status, ok)
        end
        return false
    end
    self.err_time = nil
    log_debug("[Prometheus][push] send success, count:{}", #timeseries)
    return true
end

return Prometheus
