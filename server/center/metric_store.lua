--metric_store.lua
--center 侧指标聚合存储（纯逻辑，无副作用，便于单测）
--各节点按周期上报本地指标样本，center 按节点维度保存最新值并汇总输出
--counter 为累计值语义（center 侧直接覆盖），gauge 为当前值语义（center 侧直接覆盖）

local MetricFormat  = import("feature/metric_format.lua")

local MetricStore   = {}

--新建存储
function MetricStore.new()
    return { nodes = {} }
end

--合并节点上报载荷
--payload: { id = 节点id, boot = 启动标识, samples = { {name, kind, labels, value}, ... } }
--返回: 是否合并成功
function MetricStore.merge(store, payload)
    if not payload or not payload.id then
        return false
    end
    local node = store.nodes[payload.id]
    if not node then
        node = { id = payload.id, series = {} }
        store.nodes[payload.id] = node
    end
    --节点重启（启动标识变化）时重置该节点累计值，避免新旧值混用
    if node.boot and payload.boot and node.boot ~= payload.boot then
        node.series = {}
    end
    node.boot = payload.boot
    node.report_time = quanta.now_ms
    for _, sample in ipairs(payload.samples or {}) do
        local name, kind, key, value = sample[1], sample[2], sample[3], sample[4]
        if name and key then
            local sid = name .. "\1" .. key
            local item = node.series[sid]
            if not item or item.key ~= key then
                item = { name = name, kind = kind, key = key, labels = MetricFormat.parse_labels(key) }
                node.series[sid] = item
            end
            item.kind = kind
            item.value = value
        end
    end
    return true
end

--移除节点（连接断开/下线）
function MetricStore.remove(store, id)
    if store.nodes[id] then
        store.nodes[id] = nil
        return true
    end
    return false
end

--清空存储
function MetricStore.clear(store)
    store.nodes = {}
end

--聚合快照：所有节点的样本列表（按指标名、标签排序）
function MetricStore.snapshot(store)
    local samples = {}
    for _, node in pairs(store.nodes) do
        for _, item in pairs(node.series) do
            samples[#samples + 1] = {
                name = item.name,
                kind = item.kind,
                labels = item.labels,
                value = item.value,
            }
        end
    end
    return MetricFormat.sort_samples(samples)
end

--已上报节点数量
function MetricStore.count(store)
    local count = 0
    for _ in pairs(store.nodes) do
        count = count + 1
    end
    return count
end

--查找节点样本（测试与调试用）
function MetricStore.find(store, id, name, labels_key)
    local node = store.nodes[id]
    if not node then
        return nil
    end
    for _, item in pairs(node.series) do
        if item.name == name and (not labels_key or item.key == labels_key) then
            return item
        end
    end
    return nil
end

return MetricStore
