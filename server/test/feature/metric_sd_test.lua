--metric_sd_test.lua
--Prometheus HTTP SD 数据构建用例（中心化采集：全部指标由center汇总，SD仅给出center自身端点）

local log_info      = logger.info
local json          = require("ljson")

local TestCase      = import("test/case.lua")
local MetricSDTest  = class(TestCase)

function MetricSDTest:run()
    local MetricSD = import("center/metric_sd.lua")

    --1. 中心化采集：只暴露 center 自身端点
    local list = MetricSD.build("10.0.0.11:10301", { service = "center", cluster = "1", region = "1" })
    self:check_equal("sd group count", #list, 1)
    self:check_equal("sd target count", list[1] and #list[1].targets, 1)
    self:check_equal("sd target", list[1] and list[1].targets[1], "10.0.0.11:10301")
    self:check_equal("sd label service", list[1] and list[1].labels.service, "center")
    self:check_equal("sd label cluster", list[1] and list[1].labels.cluster, "1")
    self:check_equal("sd label region", list[1] and list[1].labels.region, "1")

    --2. 未开启 pull 输出时为空
    self:check_equal("sd nil target", #MetricSD.build(nil), 0)
    self:check_equal("sd empty target", #MetricSD.build(""), 0)
    self:check_equal("sd no labels", #MetricSD.build("10.0.0.11:10301")[1].labels, 0)

    --3. JSON 编码：连续数组编为 JSON array，空列表编为 "[]"（HTTP SD 要求数组）
    local text = json.encode(list, false, true)
    self:check_true("sd json array", text:sub(1, 1) == "[" and text:sub(-1) == "]", text)
    self:check_true("sd json labels", text:find('"service":"center"', 1, true) ~= nil, text)
    self:check_true("sd json targets", text:find('"targets":["10.0.0.11:10301"]', 1, true) ~= nil, text)
    self:check_equal("sd empty encode", json.encode(MetricSD.build(nil), false, true), "[]")

    log_info("[metric_sd] done: center single target/json")
end

return MetricSDTest
