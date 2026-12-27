--prometheus.lua
--Prometheus remote write 推送驱动（HTTP + snappy + protobuf）
--远端兼容：Prometheus / OpenObserve 等支持 remote write 的服务
--认证配置（二选一，可选）：
--  QUANTA_PROMETHEUS_AUTH               直接作为 Authorization 头的值
--  QUANTA_PROMETHEUS_USER/PASSWD        自动拼装 Basic 认证（OpenObserve 常用）
require("luazip")

local sformat       = string.format
local log_err       = logger.err
local log_debug     = logger.debug
local pb_encode     = protobuf.encode
local pb_loadfile   = protobuf.loadfile
local snappy_encode = zip.snappy_encode
local tnow_ms       = timer.now_ms

local http_client   = quanta.http_client()

--失败日志最小间隔（秒），避免远端不可达时刷屏
local LOG_INTERVAL_S = 60

local Prometheus = class()
local prop = property(Prometheus)
prop:reader("headers", {})          --headers
prop:reader("prom_url", nil)        --prom_url
prop:reader("err_time", nil)        --上次错误日志时间

function Prometheus:__init(url)
    self.prom_url = url or environ.get("QUANTA_PROMETHEUS_URL")
    if not self.prom_url then
        return
    end
    --加载协议（不存在时禁用推送，避免编码报错）
    if not pb_loadfile("proto/prometheus.pb") then
        log_err("[Prometheus][init] load proto/prometheus.pb failed, push disabled!")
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
    log_debug("[Prometheus][init] prometheus url: {}", self.prom_url)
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

--推送指标快照（samples 来自 quanta.metric:snapshot()）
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
