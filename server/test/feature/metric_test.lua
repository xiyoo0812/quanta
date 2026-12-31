--metric_test.lua
--指标采集/渲染/HTTP pull 端到端用例

local log_info      = logger.info
local sformat       = string.format

local thread_mgr    = quanta.get("thread_mgr")
local event_mgr     = quanta.get("event_mgr")

local TestCase      = import("test/case.lua")
local MetricTest    = class(TestCase)

local PULL_PORT     = 19101

local function find_line(text, prefix, keyword)
    for line in text:gmatch("[^\n]+") do
        if line:sub(1, #prefix) == prefix and (not keyword or line:find(keyword, 1, true)) then
            return line
        end
    end
end

local function labels_text(labels)
    local text = ""
    for _, kv in ipairs(labels) do
        text = text .. kv[1] .. "=" .. kv[2] .. ";"
    end
    return text
end

function MetricTest:run()
    --加载采集核心（测试环境 QUANTA_METRIC_MODE=0，这里直接构造 pull 驱动做端到端验证）
    import("feature/metric.lua")
    local metric = quanta.metric

    ------------------------------------------------------------------
    --1. 公共标签
    ------------------------------------------------------------------
    local base_text = labels_text(metric.labels)
    self:check_true("base label service", base_text:find("service=test;", 1, true) ~= nil, base_text)
    self:check_true("base label no instance conflict", base_text:find("instance=", 1, true) == nil, base_text)
    self:check_true("base label cluster/region/env",
        base_text:find("cluster=1;", 1, true) and base_text:find("region=1;", 1, true) and base_text:find("env=develop;", 1, true),
        base_text)

    ------------------------------------------------------------------
    --2. 网络协议流量采集（接口与原先一致）
    ------------------------------------------------------------------
    metric:collect_traffic("rpc_recv", "rpc_test_method", 100)
    metric:collect_traffic("rpc_recv", "rpc_test_method", 50)
    metric:collect_traffic("pb_send", "NID_HEARTBEAT_REQ", 24)

    ------------------------------------------------------------------
    --3. 通用指标接口
    ------------------------------------------------------------------
    metric:inc_counter("demo_requests_total", 2, { module = "demo" })
    metric:inc_counter("demo_requests_total", 3, { module = "demo" })
    metric:set_gauge("ccu", 10, { scope = "lobby" })
    metric:set_gauge("ccu", 15, { scope = "lobby" })
    metric:add_gauge("demo_queue", 4, { module = "demo" })
    metric:add_gauge("demo_queue", -1, { module = "demo" })

    ------------------------------------------------------------------
    --4. 事件通道（通用上报事件；DAU/CCU 走 online_stat 专用链路）
    ------------------------------------------------------------------
    event_mgr:notify_trigger("on_metric_event", "demo_events_total", 1, { module = "demo" }, "counter")
    event_mgr:notify_trigger("on_metric_event", "demo_temp", 36.5, { module = "demo" }, "gauge")

    ------------------------------------------------------------------
    --5. 快照内容与排序
    ------------------------------------------------------------------
    local samples = metric:snapshot()
    local sorted = true
    for i = 2, #samples do
        if samples[i - 1].name > samples[i].name then
            sorted = false
            break
        end
    end
    self:check_true("snapshot sorted by name", sorted, #samples)

    local function find_sample(name, search)
        for _, sample in ipairs(samples) do
            if sample.name == name then
                if not search or labels_text(sample.labels):find(search, 1, true) then
                    return sample
                end
            end
        end
    end

    local bytes = find_sample("traffic_bytes_total", "protocol=rpc_test_method;")
    self:check_equal("traffic bytes sum", bytes and bytes.value, 150)
    local count = find_sample("traffic_count_total", "protocol=rpc_test_method;")
    self:check_equal("traffic count sum", count and count.value, 2)
    local pb_bytes = find_sample("traffic_bytes_total", "protocol=NID_HEARTBEAT_REQ;")
    self:check_equal("pb traffic bytes", pb_bytes and pb_bytes.value, 24)
    local demo = find_sample("demo_requests_total", "module=demo;")
    self:check_equal("counter accumulate", demo and demo.value, 5)
    local queue = find_sample("demo_queue", "module=demo;")
    self:check_equal("gauge add", queue and queue.value, 3)
    local ccu = find_sample("ccu", "scope=lobby;")
    self:check_equal("gauge set", ccu and ccu.value, 15)
    local evt = find_sample("demo_events_total", "module=demo;")
    self:check_equal("event counter", evt and evt.value, 1)
    local temp = find_sample("demo_temp", "module=demo;")
    self:check_equal("event gauge", temp and temp.value, 36.5)

    ------------------------------------------------------------------
    --6. 上报载荷与变化检测（节点 -> center）
    ------------------------------------------------------------------
    local report = metric:build_report()
    self:check_equal("report node id", report.id, quanta.id)
    self:check_true("report boot id", type(report.boot) == "string" and #report.boot > 0, report.boot)
    local counter_count, gauge_count = 0, 0
    for _, sample in ipairs(report.samples) do
        self:check_true("report sample fields", #sample == 4, #sample)
        if sample[2] == "counter" then
            counter_count = counter_count + 1
        elseif sample[2] == "gauge" then
            gauge_count = gauge_count + 1
        end
    end
    self:check_true("report has counter", counter_count > 0, counter_count)
    self:check_true("report has gauge", gauge_count > 0, gauge_count)
    --标签键为排序后的 "k=v"，以 \1 连接
    local sample0 = report.samples[1]
    self:check_true("report sample name", type(sample0[1]) == "string", sample0[1])
    self:check_true("report sample labels", sample0[3]:find("service=test", 1, true) ~= nil, sample0[3])

    --上报成功后基线推进：counter 不再重复上报，gauge 仍全量上报
    metric:mark_reported(report)
    local report2 = metric:build_report()
    local repeated, gauge2 = false, 0
    for _, sample in ipairs(report2.samples) do
        if sample[1] == "demo_requests_total" then
            repeated = true
        end
        if sample[2] == "gauge" then
            gauge2 = gauge2 + 1
        end
    end
    self:check_true("counter not reported again", not repeated)
    self:check_true("gauge always reported", gauge2 >= gauge_count, gauge2)
    --counter 数值变化后重新上报
    metric:inc_counter("demo_requests_total", 1, { module = "demo" })
    local report3 = metric:build_report()
    local changed = false
    for _, sample in ipairs(report3.samples) do
        if sample[1] == "demo_requests_total" then
            changed = true
        end
    end
    self:check_true("counter reported on change", changed)

    ------------------------------------------------------------------
    --7. Prometheus 文本渲染
    ------------------------------------------------------------------
    local PrometheusPull = import("driver/prometheus_pull.lua")
    local text = PrometheusPull.render(samples)
    self:check_true("render TYPE traffic counter", text:find("# TYPE traffic_bytes_total counter", 1, true) ~= nil, text)
    self:check_true("render TYPE ccu gauge", text:find("# TYPE ccu gauge", 1, true) ~= nil, text)
    self:check_true("render HELP", text:find("# HELP traffic_bytes_total ", 1, true) ~= nil, text)
    local line = find_line(text, "traffic_bytes_total{", 'protocol="rpc_test_method"')
    self:check_true("render labels sorted",
        line ~= nil
        and line:find('traffic_bytes_total{cluster="1",env="develop",host="', 1, true) == 1
        and line:find('protocol="rpc_test_method",region="1",service="test",type="rpc_recv"} 150', 1, true) ~= nil,
        line)
    local temp_line = find_line(text, "demo_temp{")
    self:check_true("render float value", temp_line ~= nil and temp_line:sub(-5) == " 36.5", temp_line)
    local ccu_line = find_line(text, "ccu{")
    self:check_true("render int value", ccu_line ~= nil and ccu_line:sub(-3) == " 15", ccu_line)

    --标签值转义：反斜杠 / 双引号 / 换行
    metric:set_gauge("escape_gauge", 1, { path = "a\"b\\c\nd" })
    local escape_text = PrometheusPull.render(metric:snapshot())
    self:check_true("render escape label", escape_text:find([[path="a\"b\\c\nd"]], 1, true) ~= nil,
        find_line(escape_text, "escape_gauge{"))

    ------------------------------------------------------------------
    --8. HTTP pull 端到端（GET /metrics）
    ------------------------------------------------------------------
    local pull = PrometheusPull(metric, sformat("127.0.0.1:%d", PULL_PORT))
    self:check_true("pull listen", pull:get_addr() ~= nil, pull:get_addr())
    self:check_equal("pull advertise", pull:get_advertise(), sformat("127.0.0.1:%d", PULL_PORT))
    thread_mgr:sleep(100)

    local http_client = quanta.http_client()
    local ok, status, body = http_client:call_get(sformat("http://127.0.0.1:%d/metrics", PULL_PORT))
    self:check_true("pull GET status 200", ok == true and status == 200, { ok, status })
    self:check_true("pull body is string", type(body) == "string", type(body))
    self:check_true("pull body TYPE line", type(body) == "string" and body:find("# TYPE traffic_bytes_total counter", 1, true) ~= nil)
    self:check_true("pull body sample", type(body) == "string" and body:find('protocol="rpc_test_method"', 1, true) ~= nil)

    --释放监听端口
    local server = pull:get_server()
    if server then
        server:on_quit()
    end

    ------------------------------------------------------------------
    --9. push 端到端（remote write 编码 + HTTP POST）
    ------------------------------------------------------------------
    require("luazip")
    local Prometheus = import("driver/prometheus.lua")
    local HttpServer = import("network/http_server.lua")
    local PUSH_PORT = PULL_PORT + 1
    local received = {}
    local push_srv = HttpServer()
    push_srv:listen("127.0.0.1", PUSH_PORT)
    push_srv:register_post("/api/v1/write", function(url, payload, params, headers)
        received.body = payload
        received.headers = headers
        return { code = 0 }
    end)
    thread_mgr:sleep(100)

    local pusher = Prometheus(sformat("http://127.0.0.1:%d/api/v1/write", PUSH_PORT))
    self:check_true("pusher init", pusher:get_prom_url() ~= nil, pusher:get_prom_url())
    local push_ok = pusher:push(metric:snapshot())
    self:check_true("push success", push_ok == true)
    self:check_true("push body received", type(received.body) == "string" and #received.body > 0, type(received.body))

    local req = protobuf.decode("prometheus.WriteRequest", zip.snappy_decode(received.body))
    self:check_true("push timeseries decoded", req and req.timeseries and #req.timeseries > 0, req and #req.timeseries)
    local found = false
    for _, ts in ipairs(req.timeseries or {}) do
        local labels = {}
        for _, kv in ipairs(ts.labels) do
            labels[kv.name] = kv.value
        end
        if labels.__name__ == "traffic_bytes_total" and labels.protocol == "rpc_test_method" then
            found = ts.samples and ts.samples[1] and ts.samples[1].value == 150
            break
        end
    end
    self:check_true("push sample value", found)
    push_srv:on_quit()

    log_info("[metric] done: snapshot/render/http pull/push/report")
end

return MetricTest
