--metric_sd.lua
--构建 Prometheus HTTP SD 数据
--中心化采集后，全部指标由 center 汇总并统一暴露，SD 只需给出 center 自身端点
--返回: { { targets = {"host:port", ...}, labels = { service = ..., cluster = ..., region = ... } }, ... }
local MetricSD = {}

--advertise: center 暴露的指标端点("host:port")，为空表示未开启 pull 输出
--labels:   附加到 target 上的标签
function MetricSD.build(advertise, labels)
    if not advertise or advertise == "" then
        return {}
    end
    return { { targets = { advertise }, labels = labels or {} } }
end

return MetricSD
