--metric_center_test.lua
--center 侧指标聚合用例：多节点合并、counter/gauge 覆盖、节点重启重置、节点下线清理、聚合快照与渲染

local log_info      = logger.info

local TestCase      = import("test/case.lua")
local MetricCenterTest = class(TestCase)

local function labels_text(labels)
    local text = ""
    for _, kv in ipairs(labels) do
        text = text .. kv[1] .. "=" .. kv[2] .. ";"
    end
    return text
end

local function find_sample(samples, name, search)
    for _, sample in ipairs(samples) do
        if sample.name == name and (not search or labels_text(sample.labels):find(search, 1, true)) then
            return sample
        end
    end
end

function MetricCenterTest:run()
    local MetricStore    = import("center/metric_store.lua")
    local MetricFormat   = import("feature/metric_format.lua")
    local PrometheusPull = import("driver/prometheus_pull.lua")

    ------------------------------------------------------------------
    --1. 标签键解析（节点与center共用的公共格式）
    ------------------------------------------------------------------
    local labels = MetricFormat.parse_labels("cluster=1\1env=develop\1service=lobby")
    self:check_equal("label parse count", #labels, 3)
    self:check_equal("label parse name", labels[1][1], "cluster")
    self:check_equal("label parse value", labels[1][2], "1")
    self:check_equal("label parse last", labels[3][2], "lobby")
    self:check_equal("label parse empty", #MetricFormat.parse_labels(""), 0)
    self:check_equal("label parse nil", #MetricFormat.parse_labels(nil), 0)

    ------------------------------------------------------------------
    --2. 多节点合并
    ------------------------------------------------------------------
    local store = MetricStore.new()
    self:check_equal("store empty", MetricStore.count(store), 0)

    MetricStore.merge(store, {
        id = 100, boot = "boot_a",
        samples = {
            { "traffic_bytes_total", "counter", "process=lobby-1\1protocol=rpc_heartbeat", 150 },
            { "ccu", "gauge", "process=lobby-1\1service=lobby", 10 },
        },
    })
    MetricStore.merge(store, {
        id = 200, boot = "boot_b",
        samples = {
            { "traffic_bytes_total", "counter", "process=gateway-1\1protocol=rpc_heartbeat", 80 },
        },
    })
    self:check_equal("store node count", MetricStore.count(store), 2)
    self:check_true("merge invalid payload", MetricStore.merge(store, nil) == false)

    ------------------------------------------------------------------
    --3. counter 累计值覆盖 / gauge 当前值覆盖
    ------------------------------------------------------------------
    MetricStore.merge(store, {
        id = 100, boot = "boot_a",
        samples = {
            { "traffic_bytes_total", "counter", "process=lobby-1\1protocol=rpc_heartbeat", 300 },
            { "ccu", "gauge", "process=lobby-1\1service=lobby", 25 },
        },
    })
    local lobby_traffic = MetricStore.find(store, 100, "traffic_bytes_total", "process=lobby-1\1protocol=rpc_heartbeat")
    self:check_equal("counter overwrite", lobby_traffic and lobby_traffic.value, 300)
    local lobby_ccu = MetricStore.find(store, 100, "ccu", "process=lobby-1\1service=lobby")
    self:check_equal("gauge overwrite", lobby_ccu and lobby_ccu.value, 25)
    local gateway_traffic = MetricStore.find(store, 200, "traffic_bytes_total", "process=gateway-1\1protocol=rpc_heartbeat")
    self:check_equal("other node untouched", gateway_traffic and gateway_traffic.value, 80)

    ------------------------------------------------------------------
    --4. 节点重启（boot变化）重置累计值
    ------------------------------------------------------------------
    MetricStore.merge(store, {
        id = 100, boot = "boot_a2",
        samples = {
            { "traffic_bytes_total", "counter", "process=lobby-1\1protocol=rpc_heartbeat", 20 },
        },
    })
    local restart_traffic = MetricStore.find(store, 100, "traffic_bytes_total", "process=lobby-1\1protocol=rpc_heartbeat")
    self:check_equal("restart reset counter", restart_traffic and restart_traffic.value, 20)
    self:check_true("restart clear old series", MetricStore.find(store, 100, "ccu") == nil)

    ------------------------------------------------------------------
    --5. 节点下线清理
    ------------------------------------------------------------------
    self:check_true("remove node", MetricStore.remove(store, 200) == true)
    self:check_equal("node count after remove", MetricStore.count(store), 1)
    self:check_true("remove missing node", MetricStore.remove(store, 999) == false)

    ------------------------------------------------------------------
    --6. 上报载荷编解码往返（模拟节点->center的RPC传输）
    ------------------------------------------------------------------
    local payload = {
        id = 300, boot = "boot_d",
        samples = {
            { "traffic_bytes_total", "counter", "process=lobby-1\1protocol=rpc_heartbeat", 512 },
            { "ccu", "gauge", "process=lobby-1\1service=lobby", 33 },
        },
    }
    local bytes = luakit.encode(payload)
    self:check_true("encode payload", type(bytes) == "string" and #bytes > 0, #bytes)
    local decoded = luakit.decode(bytes)
    self:check_equal("decode node id", decoded.id, 300)
    self:check_equal("decode boot", decoded.boot, "boot_d")
    self:check_equal("decode sample count", #decoded.samples, 2)
    self:check_equal("decode sample name", decoded.samples[1][1], "traffic_bytes_total")
    self:check_equal("decode sample kind", decoded.samples[1][2], "counter")
    self:check_equal("decode sample labels", decoded.samples[1][3], "process=lobby-1\1protocol=rpc_heartbeat")
    self:check_equal("decode sample value", decoded.samples[1][4], 512)
    --解码后的载荷可直接合并
    local wire_store = MetricStore.new()
    self:check_true("merge decoded payload", MetricStore.merge(wire_store, decoded) == true)
    local wire_item = MetricStore.find(wire_store, 300, "ccu", "process=lobby-1\1service=lobby")
    self:check_equal("decoded gauge value", wire_item and wire_item.value, 33)

    ------------------------------------------------------------------
    --7. 聚合快照与渲染
    ------------------------------------------------------------------
    local samples = MetricStore.snapshot(store)
    local sorted = true
    for i = 2, #samples do
        if samples[i - 1].name > samples[i].name then
            sorted = false
            break
        end
    end
    self:check_true("snapshot sorted", sorted, #samples)
    local traffic = find_sample(samples, "traffic_bytes_total", "process=lobby-1;")
    self:check_equal("snapshot value", traffic and traffic.value, 20)
    self:check_equal("snapshot kind", traffic and traffic.kind, "counter")

    local text = PrometheusPull.render(samples)
    self:check_true("render TYPE", text:find("# TYPE traffic_bytes_total counter", 1, true) ~= nil, text)
    self:check_true("render label process", text:find('process="lobby-1"', 1, true) ~= nil, text)
    self:check_true("render label protocol", text:find('protocol="rpc_heartbeat"', 1, true) ~= nil, text)

    ------------------------------------------------------------------
    --8. MetricMgr：接收上报 -> 聚合 -> 节点下线清理
    ------------------------------------------------------------------
    import("center/metric_mgr.lua")
    local metric_mgr = quanta.metric_mgr
    self:check_true("metric_mgr created", metric_mgr ~= nil)
    metric_mgr:rpc_metric_report(nil, {
        id = 900, boot = "boot_c",
        samples = {
            { "demo_total", "counter", "process=demo-1\1service=test", 42 },
        },
    })
    self:check_true("mgr node count", metric_mgr:get_node_count() >= 1)
    local mgr_samples = metric_mgr:snapshot()
    local demo = find_sample(mgr_samples, "demo_total", "process=demo-1;")
    self:check_equal("mgr sample value", demo and demo.value, 42)
    --节点下线后清理该节点指标
    metric_mgr:on_service_node_closed({ id = 900 })
    local after_samples = metric_mgr:snapshot()
    self:check_true("mgr remove node", find_sample(after_samples, "demo_total", "process=demo-1;") == nil)

    log_info("[metric_center] done: merge/overwrite/restart/remove/snapshot/render")
end

return MetricCenterTest
