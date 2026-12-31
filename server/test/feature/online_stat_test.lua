--online_stat_test.lua
--在线统计纯逻辑用例：DAU 用户集合去重/清零、CCU 明细表、心跳超时剔除、指标快照与渲染

local log_info      = logger.info

local TestCase      = import("test/case.lua")
local OnlineStatTest = class(TestCase)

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

function OnlineStatTest:run()
    local OnlineStat    = import("feature/online_stat.lua")
    local PrometheusPull = import("driver/prometheus_pull.lua")

    ------------------------------------------------------------------
    --1. DAU 用户集合：去重
    ------------------------------------------------------------------
    local stat = OnlineStat.new()
    self:check_equal("stat empty", OnlineStat.user_count(stat), 0)

    local added, count = OnlineStat.add_users(stat, { "u1", "u2", "u1" })
    self:check_equal("add users count", count, 2)
    self:check_equal("add users list", #added, 2)
    self:check_equal("user count", OnlineStat.user_count(stat), 2)
    self:check_true("has user", OnlineStat.has_user(stat, "u1"))
    self:check_true("has not user", not OnlineStat.has_user(stat, "u9"))

    --重复上报不增加计数
    local _, again = OnlineStat.add_users(stat, { "u1", "u2" })
    self:check_equal("add users repeat", again, 0)
    self:check_equal("user count repeat", OnlineStat.user_count(stat), 2)

    --空值与非法值被忽略
    local _, invalid = OnlineStat.add_users(stat, { "", "u3" })
    self:check_equal("add invalid", invalid, 1)
    self:check_equal("user count invalid", OnlineStat.user_count(stat), 3)

    ------------------------------------------------------------------
    --2. DAU 用户列表有序
    ------------------------------------------------------------------
    local users = OnlineStat.user_list(stat)
    self:check_equal("user list size", #users, 3)
    self:check_equal("user list sorted", users[1], "u1")
    self:check_equal("user list last", users[3], "u3")

    ------------------------------------------------------------------
    --3. 每日清零
    ------------------------------------------------------------------
    OnlineStat.clear_users(stat)
    self:check_equal("clear users count", OnlineStat.user_count(stat), 0)
    self:check_true("clear users empty", not OnlineStat.has_user(stat, "u1"))
    --清零后同一用户可再次计入
    local _, re_add = OnlineStat.add_users(stat, { "u1" })
    self:check_equal("re-add after clear", re_add, 1)

    ------------------------------------------------------------------
    --4. CCU 明细表
    ------------------------------------------------------------------
    local ccu_stat = OnlineStat.new()
    OnlineStat.set_ccu(ccu_stat, 100, {
        value = 10,
        labels = { { "lobby", "lobby-1" } },
        time = 1000,
    })
    OnlineStat.set_ccu(ccu_stat, 200, {
        value = 25,
        labels = { { "lobby", "lobby-2" } },
        time = 1000,
    })
    self:check_equal("ccu total", OnlineStat.ccu_total(ccu_stat), 35)
    self:check_equal("ccu list size", #OnlineStat.ccu_list(ccu_stat), 2)
    --明细按 key 排序, 保证输出稳定
    local ccu_list = OnlineStat.ccu_list(ccu_stat)
    self:check_equal("ccu list order", ccu_list[1].labels[1][2], "lobby-1")
    --覆盖上报
    OnlineStat.set_ccu(ccu_stat, 100, {
        value = 30,
        labels = { { "lobby", "lobby-1" } },
        time = 1001,
    })
    self:check_equal("ccu overwrite", OnlineStat.ccu_total(ccu_stat), 55)
    --移除 lobby
    self:check_true("ccu remove", OnlineStat.remove_ccu(ccu_stat, 100))
    self:check_equal("ccu total after remove", OnlineStat.ccu_total(ccu_stat), 25)
    self:check_true("ccu remove missing", not OnlineStat.remove_ccu(ccu_stat, 100))

    ------------------------------------------------------------------
    --5. CCU 心跳超时剔除
    ------------------------------------------------------------------
    OnlineStat.set_ccu(ccu_stat, 300, {
        value = 7,
        labels = { { "lobby", "lobby-3" } },
        time = 1000,
    })
    self:check_equal("ccu total before timeout", OnlineStat.ccu_total(ccu_stat), 32)
    --now=1030, timeout=60 => 未超时
    self:check_equal("cleanup none", OnlineStat.cleanup_ccu(ccu_stat, 1030, 60), 0)
    --now=1100, timeout=60 => 超时
    self:check_equal("cleanup timeout", OnlineStat.cleanup_ccu(ccu_stat, 1100, 60), 2)
    self:check_equal("ccu total after timeout", OnlineStat.ccu_total(ccu_stat), 0)
    --timeout<=0 时不清理
    OnlineStat.set_ccu(ccu_stat, 400, { value = 1, labels = {}, time = 1000 })
    self:check_equal("cleanup disabled", OnlineStat.cleanup_ccu(ccu_stat, 999999, 0), 0)
    self:check_equal("ccu keep", OnlineStat.ccu_total(ccu_stat), 1)

    ------------------------------------------------------------------
    --6. 指标快照
    ------------------------------------------------------------------
    local snap_stat = OnlineStat.new()
    OnlineStat.add_users(snap_stat, { "a", "b", "c" })
    OnlineStat.set_ccu(snap_stat, 100, {
        value = 12,
        labels = { { "lobby", "lobby-1" } },
        time = 1000,
    })
    local samples = OnlineStat.snapshot(snap_stat, { { "cluster", "1" } })
    self:check_equal("snapshot size", #samples, 3)
    local dau = find_sample(samples, "dau", "cluster=1;")
    self:check_equal("snapshot dau", dau and dau.value, 3)
    self:check_equal("snapshot dau kind", dau and dau.kind, "gauge")
    local ccu = find_sample(samples, "ccu", "lobby=lobby-1;")
    self:check_equal("snapshot ccu", ccu and ccu.value, 12)
    local total = find_sample(samples, "ccu_total", "cluster=1;")
    self:check_equal("snapshot ccu_total", total and total.value, 12)

    ------------------------------------------------------------------
    --7. Prometheus 渲染
    ------------------------------------------------------------------
    local text = PrometheusPull.render(samples)
    self:check_true("render dau type", text:find("# TYPE dau gauge", 1, true) ~= nil, text)
    self:check_true("render ccu label", text:find('lobby="lobby-1"', 1, true) ~= nil, text)
    self:check_true("render ccu_total", text:find("ccu_total", 1, true) ~= nil, text)

    log_info("[online_stat] done: dau dedup/clear, ccu table/timeout, snapshot/render")
end

return OnlineStatTest
