--dau_mgr_test.lua
--center 侧在线数据管理器用例：DAU 增量去重、跨天处理、过期数据丢弃、CCU 汇总、快照与持久化

local log_info      = logger.info

local TestCase      = import("test/case.lua")
local DauMgrTest    = class(TestCase)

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

function DauMgrTest:setup()
    self:prepare_temp()
end

function DauMgrTest:run()
    --持久化目录指向用例临时目录, 避免污染真实数据目录
    quanta.setenv("QUANTA_DAU_STORE_PATH", self:temp_path())
    import("center/dau_mgr.lua")
    local dau_mgr = quanta.dau_mgr
    self:check_true("dau_mgr created", dau_mgr ~= nil)
    local today = dau_mgr.day
    self:check_true("day id", today > 0, today)

    ------------------------------------------------------------------
    --1. DAU 增量接收与去重
    ------------------------------------------------------------------
    dau_mgr:rpc_dau_report(nil, { id = 100, name = "lobby-1", day = today, users = { "t1", "t2" } })
    self:check_equal("dau after report", dau_mgr:get_dau(), 2)
    --重复上报不重复计数
    dau_mgr:rpc_dau_report(nil, { id = 100, name = "lobby-1", day = today, users = { "t1", "t2" } })
    self:check_equal("dau after repeat", dau_mgr:get_dau(), 2)
    --另一个 lobby 的用户累加
    dau_mgr:rpc_dau_report(nil, { id = 200, name = "lobby-2", day = today, users = { "t3", "t2" } })
    self:check_equal("dau after merge", dau_mgr:get_dau(), 3)

    ------------------------------------------------------------------
    --2. 过期数据丢弃(center 已跨天, lobby 残留昨日增量)
    ------------------------------------------------------------------
    dau_mgr:rpc_dau_report(nil, { id = 100, name = "lobby-1", day = today - 1, users = { "old1" } })
    self:check_equal("dau stale ignored", dau_mgr:get_dau(), 3)

    ------------------------------------------------------------------
    --3. 非法载荷
    ------------------------------------------------------------------
    dau_mgr:rpc_dau_report(nil, nil)
    dau_mgr:rpc_ccu_report(nil, nil)
    self:check_equal("dau after invalid", dau_mgr:get_dau(), 3)

    ------------------------------------------------------------------
    --4. CCU 汇总
    ------------------------------------------------------------------
    dau_mgr:rpc_ccu_report(nil, {
        id = 100, name = "lobby-1", service = "lobby", region = 1, cluster = 1,
        host = "10.0.0.1", ccu = 10, time = quanta.now,
    })
    self:check_equal("ccu after report", dau_mgr:get_ccu(), 10)
    dau_mgr:rpc_ccu_report(nil, {
        id = 200, name = "lobby-2", service = "lobby", region = 1, cluster = 1,
        host = "10.0.0.2", ccu = 25, time = quanta.now,
    })
    self:check_equal("ccu after merge", dau_mgr:get_ccu(), 35)
    --同一 lobby 覆盖上报
    dau_mgr:rpc_ccu_report(nil, {
        id = 100, name = "lobby-1", service = "lobby", region = 1, cluster = 1,
        host = "10.0.0.1", ccu = 12, time = quanta.now,
    })
    self:check_equal("ccu overwrite", dau_mgr:get_ccu(), 37)

    ------------------------------------------------------------------
    --5. 指标快照
    ------------------------------------------------------------------
    local samples = dau_mgr:snapshot()
    local dau = find_sample(samples, "dau", "cluster=")
    self:check_equal("snapshot dau", dau and dau.value, 3)
    local ccu1 = find_sample(samples, "ccu", "lobby=lobby-1;")
    self:check_equal("snapshot ccu lobby1", ccu1 and ccu1.value, 12)
    self:check_true("snapshot ccu lobby label", ccu1 ~= nil and labels_text(ccu1.labels):find("lobby_id=100;", 1, true) ~= nil)
    local ccu2 = find_sample(samples, "ccu", "lobby=lobby-2;")
    self:check_equal("snapshot ccu lobby2", ccu2 and ccu2.value, 25)
    local total = find_sample(samples, "ccu_total", "cluster=")
    self:check_equal("snapshot ccu_total", total and total.value, 37)

    ------------------------------------------------------------------
    --6. 持久化: 当日用户已落盘
    ------------------------------------------------------------------
    local store = dau_mgr.store
    local stored = store:load_users(today)
    self:check_equal("persist users size", #stored, 3)

    ------------------------------------------------------------------
    --7. 跨天: 归档并清零二级缓存
    ------------------------------------------------------------------
    local next_day = today + 1
    dau_mgr:rpc_dau_report(nil, { id = 100, name = "lobby-1", day = next_day, users = { "n1" } })
    self:check_equal("day rolled", dau_mgr.day, next_day)
    self:check_equal("dau after roll", dau_mgr:get_dau(), 1)
    --昨日计数已归档
    self:check_equal("archived count", store:load_count(today), 3)

    ------------------------------------------------------------------
    --8. CCU 心跳超时剔除
    ------------------------------------------------------------------
    dau_mgr:rpc_ccu_report(nil, { id = 300, name = "lobby-3", ccu = 7, time = quanta.now })
    self:check_equal("ccu with lobby3", dau_mgr:get_ccu(), 44)
    --把 lobby3 的时间戳改旧, 触发超时剔除
    local stat = dau_mgr.stat
    stat.ccus[300].time = quanta.now - 3600
    local OnlineStat = import("feature/online_stat.lua")
    local removed = OnlineStat.cleanup_ccu(stat, quanta.now, 60)
    self:check_equal("ccu timeout removed", removed, 1)
    self:check_equal("ccu after timeout", dau_mgr:get_ccu(), 37)

    log_info("[dau_mgr] done: dau dedup/roll/stale, ccu merge/timeout, snapshot/persist")
end

function DauMgrTest:on_cleanup()
    self:cleanup_temp()
end

return DauMgrTest
