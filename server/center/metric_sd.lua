--metric_sd.lua
--构建 Prometheus HTTP SD 数据：按 (service, cluster, region) 聚合已暴露 metrics 端点的注册节点
local tsort         = table.sort
local sformat       = string.format

local MetricSD = {}

--service_list: map<service_name, map<token, node>>
--node.metrics: 指标端点地址（"host:port"，未暴露则为 nil）
--返回: { { targets = {"host:port", ...}, labels = { service = ..., cluster = ..., region = ... } }, ... }
function MetricSD.build(service_list)
    local groups = {}
    for serv_name, services in pairs(service_list or {}) do
        for _, node in pairs(services) do
            local metrics = node.metrics
            if metrics and metrics ~= "" then
                local cluster = tostring(node.cluster or "")
                local region = tostring(node.region or "")
                local key = sformat("%s\1%s\1%s", serv_name, cluster, region)
                local group = groups[key]
                if not group then
                    group = {
                        targets = {},
                        seen = {},
                        labels = { service = serv_name, cluster = cluster, region = region },
                    }
                    groups[key] = group
                end
                --同一地址只保留一个，避免节点重连瞬间出现重复 target
                if not group.seen[metrics] then
                    group.seen[metrics] = true
                    group.targets[#group.targets + 1] = metrics
                end
            end
        end
    end
    local list = {}
    for _, group in pairs(groups) do
        tsort(group.targets)
        list[#list + 1] = { targets = group.targets, labels = group.labels }
    end
    tsort(list, function(a, b)
        if a.labels.service ~= b.labels.service then
            return a.labels.service < b.labels.service
        end
        if a.labels.cluster ~= b.labels.cluster then
            return a.labels.cluster < b.labels.cluster
        end
        return a.labels.region < b.labels.region
    end)
    return list
end

return MetricSD
