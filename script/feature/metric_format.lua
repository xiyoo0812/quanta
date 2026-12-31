--metric_format.lua
--指标样本的公共格式处理(纯函数, 无副作用)
--标签键: 按标签名排序后以 "k=v" 用 \1 连接，既是样本唯一键也是跨进程传输格式
--center 侧聚合与节点侧采集共用该格式，保证两端标签语义一致

local tsort         = table.sort

local MetricFormat = {}

--解析标签键: "k1=v1\1k2=v2" -> {{k1,v1},{k2,v2}}
function MetricFormat.parse_labels(key)
    local labels = {}
    if not key or key == "" then
        return labels
    end
    for kv in key:gmatch("[^\1]+") do
        local name, value = kv:match("^([^=]*)=(.*)$")
        if name then
            labels[#labels + 1] = { name, value }
        end
    end
    return labels
end

--样本排序: 按指标名、标签名、标签值排序
--prometheus 文本输出要求同一指标名的样本连续且有序，故统一在此排序
function MetricFormat.sort_samples(samples)
    tsort(samples, function(a, b)
        if a.name ~= b.name then
            return a.name < b.name
        end
        local la, lb = a.labels, b.labels
        local count = #la < #lb and #la or #lb
        for i = 1, count do
            if la[i][1] ~= lb[i][1] then
                return la[i][1] < lb[i][1]
            end
            if la[i][2] ~= lb[i][2] then
                return la[i][2] < lb[i][2]
            end
        end
        return #la < #lb
    end)
    return samples
end

return MetricFormat
