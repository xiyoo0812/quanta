--online_reporter.lua
--lobby 侧在线数据上报器(CCU + DAU 一级缓存)
--1. CCU: 周期上报本 lobby 的在线人数与 lobby 标识(名称/节点id/大区/集群/主机)
--   center 侧汇总各 lobby 明细, 并给出全服在线总数
--2. DAU: 内存维护"当日已登录玩家 userid 列表"(一级缓存), 每分钟把新增玩家增量上报给 center
--   center 侧持有全服二级缓存(当日去重)并每日清零, 详见 center/dau_mgr.lua
--
--说明: DAU 的采集点选在 lobby 的"玩家登录成功"而非 login 服务的"账号登录成功",
--      因为只有 lobby 侧持有玩家级 user_id 与完整玩家集合, 账号级登录无法还原当日活跃玩家

local log_info      = logger.info
local log_debug     = logger.debug
local log_err       = logger.err

local event_mgr     = quanta.get("event_mgr")
local timer_mgr     = quanta.get("timer_mgr")
local player_mgr    = quanta.get("player_mgr")

local OnlineStat    = import("feature/online_stat.lua")

--上报协议名
local RPC_DAU_REPORT = "rpc_dau_report"
local RPC_CCU_REPORT = "rpc_ccu_report"
--DAU 增量上报周期(毫秒)
local DAU_INTERVAL_MS = 60000
--CCU 上报周期(秒), 与指标上报周期保持一致
local CCU_INTERVAL = environ.number("QUANTA_METRIC_INTERVAL", 5)
--失败日志最小间隔(秒), 避免 center 不可达时刷屏
local LOG_INTERVAL_S = 60
--在线状态: 只有 INLINE 才计入 CCU(LOADING/OFFLINE/CLOSE 均不计)
local ONL_INLINE    = quanta.enum("OnlineStatus", "INLINE")
--上报总开关(0:关闭在线数据上报)
local ONLINE_REPORT = environ.number("QUANTA_ONLINE_REPORT", 1)

local OnlineReporter = singleton()
local prop = property(OnlineReporter)
prop:reader("stat", nil)       --一级缓存: 当日已登录用户集合
prop:reader("day", 0)          --当前自然日标识
prop:reader("pending", {})     --当日待上报的 userid 增量
prop:reader("carry", {})        --跨天残留增量列表 { { day = 旧day, users = {userid,...} }, ... }
prop:reader("timer_id", nil)   --DAU 上报定时器
prop:reader("ccu_timer", nil)  --CCU 上报定时器
prop:reader("err_time", nil)   --上次错误日志时间

function OnlineReporter:__init()
    self.stat = OnlineStat.new()
    self.day = self:current_day()
    if ONLINE_REPORT <= 0 then
        log_info("[OnlineReporter][init] online report disabled!")
        return
    end
    --玩家登录成功: 记录 userid 到一级缓存
    event_mgr:listen_trigger(self, "on_login_success")
    --DAU 增量上报(每分钟)
    self.timer_id = timer_mgr:loop(DAU_INTERVAL_MS, function()
        self:report_dau()
    end)
    --CCU 上报
    local ccu_interval = CCU_INTERVAL > 0 and CCU_INTERVAL or 5
    self.ccu_timer = timer_mgr:loop(ccu_interval * 1000, function()
        self:report_ccu()
    end)
    log_info("[OnlineReporter][init] online reporter startup! name:{} day:{}", quanta.name, self.day)
end

--当前自然日标识(整数, 可直接比较大小判断是否跨天)
function OnlineReporter:current_day()
    local time = os.date("*t")
    return time.year * 1000 + time.yday
end

--玩家登录成功: 记录当日活跃 userid
function OnlineReporter:on_login_success(player_id, player)
    if not player then
        return
    end
    local user_id = player:get_user_id()
    if not user_id or user_id == "" or user_id == 0 then
        return
    end
    --跨天时先结转昨日增量再清空缓存
    self:roll_day()
    if OnlineStat.has_user(self.stat, user_id) then
        return
    end
    local _, count = OnlineStat.add_users(self.stat, { user_id })
    if count > 0 then
        self.pending[#self.pending + 1] = user_id
    end
end

--跨天处理: 昨日增量转入 carry 等待补发, 新的一天从空缓存开始
--carry 保留旧 day 标识, center 侧据此判断是否仍可计入昨日统计;
--发送失败时 carry 不丢弃, 下个周期继续重发, 避免跨点增量被静默吞掉
function OnlineReporter:roll_day()
    local day = self:current_day()
    if day == self.day then
        return false
    end
    log_info("[OnlineReporter][roll_day] day turn: {} -> {}", self.day, day)
    if #self.pending > 0 then
        self.carry[#self.carry + 1] = { day = self.day, users = self.pending }
    end
    OnlineStat.clear_users(self.stat)
    self.pending = {}
    self.day = day
    --立即尝试补发跨天残留, 缩短与 center 跨天清零之间的时间窗
    self:send_pending()
    return true
end

--上报 DAU 增量(每分钟一次)
--只上报新增用户, center 侧负责全服去重
function OnlineReporter:report_dau()
    --跨天时先把昨日增量结转出去, 再进入新的一天
    self:roll_day()
    local ok = self:send_pending()
    if ok then
        --上报成功后清空增量, 失败则保留, 下个周期重发
        self.pending = {}
    end
    return ok
end

--发送增量: 先补发跨天残留, 再发当日增量
function OnlineReporter:send_pending()
    --跨天残留(旧 day 标识), 按时间顺序逐个补发
    if #self.carry > 0 then
        local remains = {}
        for _, item in ipairs(self.carry) do
            if not self:send_users(item.users, item.day) then
                --发送失败, 保留该残留等待下个周期重发
                remains[#remains + 1] = item
            end
        end
        self.carry = remains
        if #remains > 0 then
            return false
        end
    end
    --当日增量
    return self:send_users(self.pending, self.day)
end

--发送指定增量(带 day 标识)
function OnlineReporter:send_users(users, day)
    if not users or #users == 0 then
        return true
    end
    local agent = quanta.center_agent
    if not agent then
        self:log_error("center agent not ready")
        return false
    end
    local payload = {
        id = quanta.id,
        name = quanta.name,
        day = day,
        users = users,
    }
    local ok = agent:send_center(RPC_DAU_REPORT, payload)
    if not ok then
        self:log_error("send dau report failed")
        return false
    end
    log_debug("[OnlineReporter][send_users] users:{} day:{}", #users, day)
    return true
end

--上报 CCU(在线人数 + lobby 标识)
function OnlineReporter:report_ccu()
    local agent = quanta.center_agent
    if not agent then
        self:log_error("center agent not ready")
        return false
    end
    local payload = {
        id = quanta.id,
        name = quanta.name,
        service = quanta.service_name,
        region = quanta.region,
        cluster = quanta.cluster,
        host = quanta.host,
        ccu = self:online_count(),
        time = quanta.now,
    }
    local ok = agent:send_center(RPC_CCU_REPORT, payload)
    if not ok then
        self:log_error("send ccu report failed")
        return false
    end
    return true
end

--统计本 lobby 在线人数(仅统计 INLINE 状态玩家)
function OnlineReporter:online_count()
    if not player_mgr then
        return 0
    end
    local count = 0
    for _, player in player_mgr:iterator() do
        if player.status == ONL_INLINE then
            count = count + 1
        end
    end
    return count
end

--上报失败日志(限频)
function OnlineReporter:log_error(reason)
    local now = quanta.now
    if not self.err_time or now - self.err_time >= LOG_INTERVAL_S then
        self.err_time = now
        log_err("[OnlineReporter][report] report to center failed: {}", reason)
    end
end

quanta.online_reporter = OnlineReporter()

return OnlineReporter
