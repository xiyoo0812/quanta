--online_reporter_test.lua
--lobby 侧上报器用例：登录事件去重、增量队列、跨天结转、无 center 时上报失败保留增量

local log_info      = logger.info

local TestCase      = import("test/case.lua")
local OnlineReporterTest = class(TestCase)

--构造一个只带 user_id 的假玩家
local function fake_player(user_id)
    return {
        get_user_id = function()
            return user_id
        end,
    }
end

function OnlineReporterTest:run()
    import("lobby/online_reporter.lua")
    local reporter = quanta.online_reporter
    self:check_true("reporter created", reporter ~= nil)
    self:check_true("reporter day", reporter.day > 0, reporter.day)

    ------------------------------------------------------------------
    --1. 登录成功: 记录 userid 到一级缓存与增量队列
    ------------------------------------------------------------------
    reporter:on_login_success("p1", fake_player("u1"))
    self:check_equal("pending size", #reporter.pending, 1)
    self:check_equal("pending userid", reporter.pending[1], "u1")
    self:check_equal("stat count", reporter.stat.count, 1)

    ------------------------------------------------------------------
    --2. 同一用户重复登录只计一次
    ------------------------------------------------------------------
    reporter:on_login_success("p2", fake_player("u1"))
    self:check_equal("pending dedup", #reporter.pending, 1)
    self:check_equal("stat dedup", reporter.stat.count, 1)

    ------------------------------------------------------------------
    --3. 不同用户累加
    ------------------------------------------------------------------
    reporter:on_login_success("p3", fake_player("u2"))
    self:check_equal("pending add", #reporter.pending, 2)
    self:check_equal("stat add", reporter.stat.count, 2)

    ------------------------------------------------------------------
    --4. 无 user_id 的玩家被忽略
    ------------------------------------------------------------------
    reporter:on_login_success("p4", fake_player(nil))
    reporter:on_login_success("p5", fake_player(""))
    reporter:on_login_success("p6", fake_player(0))
    reporter:on_login_success("p7", nil)
    self:check_equal("pending ignore invalid", #reporter.pending, 2)
    self:check_equal("stat ignore invalid", reporter.stat.count, 2)

    ------------------------------------------------------------------
    --5. 跨天: 昨日增量转入 carry, 新的一天从空缓存开始
    ------------------------------------------------------------------
    local old_day = reporter.day
    reporter.day = old_day - 1
    reporter:roll_day()
    self:check_equal("day rolled", reporter.day, old_day)
    self:check_equal("stat cleared after roll", reporter.stat.count, 0)
    self:check_equal("pending cleared after roll", #reporter.pending, 0)
    --昨日增量转入 carry, 保留旧 day 标识等待补发
    self:check_equal("carry size", #reporter.carry, 1)
    self:check_equal("carry users", reporter.carry[1] and #reporter.carry[1].users, 2)
    self:check_equal("carry day", reporter.carry[1] and reporter.carry[1].day, old_day - 1)

    ------------------------------------------------------------------
    --6. 无 center 连接时上报失败, 增量与跨天残留都保留待下个周期重发
    ------------------------------------------------------------------
    reporter:on_login_success("p8", fake_player("u3"))
    self:check_equal("pending before report", #reporter.pending, 1)
    local ok = reporter:report_dau()
    self:check_true("report failed without center", ok == false, ok)
    self:check_equal("pending kept after failure", #reporter.pending, 1)
    self:check_equal("carry kept after failure", #reporter.carry, 1)

    --人为标记为已发送, 验证成功后增量清空
    reporter.pending = {}
    reporter:on_login_success("p9", fake_player("u4"))
    self:check_equal("pending refilled", #reporter.pending, 1)

    ------------------------------------------------------------------
    --7. 在线人数统计(无玩家时为 0)
    ------------------------------------------------------------------
    self:check_equal("online count empty", reporter:online_count(), 0)

    log_info("[online_reporter] done: login dedup/pending/roll/report-fail")
end

return OnlineReporterTest
