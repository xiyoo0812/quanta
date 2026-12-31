--prometheus_pull.lua
--Prometheus pull 模式输出驱动
--QUANTA_METRIC_MODE=2 时启用，通过 HTTP 在 QUANTA_METRIC_ADDR/metrics（默认 0.0.0.0:9101）暴露指标
--Prometheus / Alloy / OpenObserve 可直接抓取该端点
--对外公告地址：QUANTA_METRIC_ADVERTISE（如 NAT/域名场景）> 监听 IP（通配时取 quanta.host/QUANTA_HOST_IP）+ 实际监听端口
local log_err       = logger.err
local log_info      = logger.info
local sformat       = string.format
local tconcat       = table.concat
local saddr         = qstring.addr

local HttpServer    = import("network/http_server.lua")

local INDUCE        = quanta.enum("PortMode", "INDUCE")

local DEFAULT_ADDR  = "0.0.0.0:9101"
local CONTENT_TYPE  = "text/plain; version=0.0.4; charset=utf-8"

local METRIC_HELP   = {
    traffic_bytes_total = "Total network traffic bytes by protocol.",
    traffic_count_total = "Total network message count by protocol.",
    dau                 = "Daily active users of the cluster (unique users logged in today).",
    ccu                 = "Current concurrent users of one lobby.",
    ccu_total           = "Current concurrent users of the whole cluster.",
}

local function is_wildcard(ip)
    return ip == nil or ip == "" or ip == "0.0.0.0" or ip == "::"
end

local PrometheusPull = class()
local prop = property(PrometheusPull)
prop:reader("metric", nil)
prop:reader("server", nil)
prop:reader("addr", nil)            --监听地址
prop:reader("advertise", nil)       --对外公告地址

function PrometheusPull:__init(metric, addr)
    self.metric = metric
    local listen_addr = addr or environ.get("QUANTA_METRIC_ADDR", DEFAULT_ADDR)
    local ip, port = saddr(listen_addr)
    if not ip or not port then
        log_err("[PrometheusPull][init] invalid listen addr:{}", listen_addr)
        return
    end
    local server = HttpServer()
    server:listen(ip, port, INDUCE)
    server:register_get("/metrics", "on_metrics", self)
    self.server = server
    self.addr = sformat("%s:%s", server:get_ip(), server:get_port())
    self.advertise = self:build_advertise(server:get_ip(), server:get_port())
    log_info("[PrometheusPull][init] metrics listen:{}, advertise:{}", self.addr, self.advertise)
end

--计算对外公告的 metrics 地址（供服务注册/服务发现使用）
--静态版本：center 汇总端复用（复用运维HTTP端口时也走此逻辑）
function PrometheusPull.make_advertise(ip, port)
    local advertise = environ.get("QUANTA_METRIC_ADVERTISE")
    if advertise then
        return advertise
    end
    return PrometheusPull.make_host_port(ip, port)
end

--通配地址转换为可路由地址（不读取 QUANTA_METRIC_ADVERTISE）
function PrometheusPull.make_host_port(ip, port)
    if is_wildcard(ip) then
        ip = quanta.host or environ.get("QUANTA_HOST_IP")
    end
    if is_wildcard(ip) then
        return nil
    end
    if ip:find(":", 1, true) then
        return sformat("[%s]:%s", ip, port)
    end
    return sformat("%s:%s", ip, port)
end

--计算对外公告的 metrics 地址（供服务注册/服务发现使用）
function PrometheusPull:build_advertise(ip, port)
    return PrometheusPull.make_advertise(ip, port)
end

--GET /metrics
function PrometheusPull:on_metrics(url, body, params, headers)
    local samples = self.metric:snapshot()
    return PrometheusPull.render(samples), { ["Content-Type"] = CONTENT_TYPE }
end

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

--将指标快照渲染为 Prometheus 文本格式（样本需按指标名、标签有序）
function PrometheusPull.render(samples)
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

return PrometheusPull
