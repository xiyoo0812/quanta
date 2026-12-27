--metric_sd_test.lua
--Prometheus HTTP SD 数据构建用例（标签分组、过滤未暴露 metrics 的节点、去重、排序）

local log_info      = logger.info
local json          = require("ljson")

local TestCase      = import("test/case.lua")
local MetricSDTest  = class(TestCase)

function MetricSDTest:run()
    local MetricSD = import("center/metric_sd.lua")

    --1. 混合数据：部分节点暴露 metrics、未暴露节点过滤、同服务跨 cluster 分组、重复地址去重
    local list = MetricSD.build({
        lobby = {
            [1] = { id = 1, metrics = "10.0.0.11:9102", cluster = 1, region = 1 },
            [2] = { id = 2, metrics = "10.0.0.11:9101", cluster = 1, region = 1 },
            [3] = { id = 3, cluster = 1, region = 1 },                              -- 未暴露 metrics
            [4] = { id = 4, metrics = "10.0.0.11:9101", cluster = 1, region = 1 },  -- 重复地址
            [5] = { id = 5, metrics = "10.0.0.22:9101", cluster = 2, region = 1 },  -- 跨 cluster
        },
        gateway = {
            [6] = { id = 6, metrics = "10.0.0.11:9201", cluster = 2, region = 1 },
        },
        cache = {
            [7] = { id = 7, cluster = 1, region = 1 },                              -- 整个服务都没有 metrics
        },
    })

    self:check_equal("sd group count", #list, 3)

    --排序：gateway / lobby(cluster1) / lobby(cluster2)
    self:check_equal("sd group0 service", list[1] and list[1].labels.service, "gateway")
    self:check_equal("sd group0 target count", list[1] and #list[1].targets, 1)
    self:check_equal("sd group0 target", list[1] and list[1].targets[1], "10.0.0.11:9201")
    self:check_equal("sd group0 cluster", list[1] and list[1].labels.cluster, "2")

    self:check_equal("sd group1 service", list[2] and list[2].labels.service, "lobby")
    self:check_equal("sd group1 cluster", list[2] and list[2].labels.cluster, "1")
    self:check_equal("sd group1 target count (dedup)", list[2] and #list[2].targets, 2)
    self:check_equal("sd group1 target0 sorted", list[2] and list[2].targets[1], "10.0.0.11:9101")
    self:check_equal("sd group1 target1 sorted", list[2] and list[2].targets[2], "10.0.0.11:9102")

    self:check_equal("sd group2 service", list[3] and list[3].labels.service, "lobby")
    self:check_equal("sd group2 cluster", list[3] and list[3].labels.cluster, "2")
    self:check_equal("sd group2 target", list[3] and list[3].targets[1], "10.0.0.22:9101")

    --2. JSON 编码：连续数组编为 JSON array，空列表编为 "[]"（HTTP SD 要求数组）
    local text = json.encode(list, false, true)
    self:check_true("sd json array", text:sub(1, 1) == "[" and text:sub(-1) == "]", text)
    self:check_true("sd json labels", text:find('"service":"lobby"', 1, true) ~= nil, text)
    self:check_true("sd json targets", text:find('"targets":["10.0.0.22:9101"]', 1, true) ~= nil, text)
    self:check_equal("sd empty encode", json.encode(MetricSD.build({}), false, true), "[]")
    self:check_equal("sd nil encode", json.encode(MetricSD.build(nil), false, true), "[]")

    log_info("[metric_sd] done: group/filter/dedup/sort/json")
end

return MetricSDTest
