--dau_mgr.lua
--center 侧在线数据管理器(DAU 二级缓存 + CCU 汇总 + 文件持久化)
--1. DAU: 接收各 lobby 每分钟上报的 userid 增量, 全服去重后作为当日 DAU, 每日清零
--2. CCU: 接收各 lobby 上报的在线人数与标识, 按 lobby 输出明细并汇总全服在线
--3. 持久化: 采用文件持久化(选型理由见 center/dau_store.lua 顶部说明)
--
--口径说明:
--   DAU = 当日(自然日)去重登录玩家数, lobby 侧一级缓存去重后增量上报, center 侧二级缓存再去重
--   CCU = 当前在线玩家数, 只统计 lobby 中状态为 INLINE 的玩家, 节点掉线后自动剔除

local log_info      = logger.info
local log_debug     = logger.debug
local log_warn      = logger.warn
local log_err       = logger.err

local event_mgr     = quanta.get("event_mgr")
local timer_mgr     = quanta.get("timer_mgr")

local OnlineStat    = import("feature/online_stat.lua")
local DauStore      = import("center/dau_store.lua")

--上报协议名
local RPC_DAU_REPORT = "rpc_dau_report"
local RPC_CCU_REPORT = "rpc_ccu_report"
--周期任务间隔(秒): 跨天检测 + CCU 超时剔除 + 归档清理
local CHECK_INTERVAL = 30
--CCU 心跳超时(秒), 超过该时间未上报的 lobby 视为下线
local CCU_TIMEOUT = environ.number("QUANTA_CCU_TIMEOUT", 60)
--DAU 归档保留天数
local KEEP_DAYS = environ.number("QUANTA_DAU_KEEP_DAYS", 30)
--持久化开关
local PERSIST = environ.number("QUANTA_DAU_PERSIST", 1)

local DauMgr = singleton()
local prop = property(DauMgr)
prop:reader("stat", nil)      --二级缓存: 全服当日用户集合 + lobby 在线明细
prop:reader("store", nil)     --文件持久化
prop:reader("day", 0)         --当前自然日标识
prop:reader("timer_id", nil)  --周期任务定时器

function DauMgr:__init()
    self.stat = OnlineStat.new()
    self.store = DauStore()
    self.day = self:current_day()
    --接收各 lobby 上报
    event_mgr:listen_event(self, RPC_DAU_REPORT)
    event_mgr:listen_event(self, RPC_CCU_REPORT)
    --恢复当日持久化数据(center 重启不丢当日 DAU)
    self:load_persist()
    --周期任务
    self.timer_id = timer_mgr:loop(CHECK_INTERVAL * 1000, function()
        self:on_check()
    end)
    log_info("[DauMgr][init] dau manager startup! day:{} persist:{}", self.day, PERSIST)
end

--当前自然日标识(整数, 可直接比较大小判断是否跨天)
function DauMgr:current_day()
    local time = os.date("*t")
    return time.year * 1000 + time.yday
end

--公共标签(dau / ccu_total)
function DauMgr:common_labels()
    return {
        { "cluster", tostring(quanta.cluster) },
        { "env", tostring(quanta.env) },
    }
end

--接收 lobby 上报的 DAU 增量
function DauMgr:rpc_dau_report(session, payload)
    if not payload or not payload.users then
        log_err("[DauMgr][rpc_dau_report] invalid payload!")
        return
    end
    local day = payload.day or self.day
    if day > self.day then
        --lobby 领先(center 尚未跨天), 先切天再接收
        self:roll_day(day)
    elseif day < self.day then
        --过期数据(center 已跨天, lobby 残留的昨日增量), 丢弃以免污染当日统计
        log_warn("[DauMgr][rpc_dau_report] stale day:{}, current:{}", day, self.day)
        return
    end
    local added, count = OnlineStat.add_users(self.stat, payload.users)
    if count > 0 then
        self:persist_users(added)
        log_debug("[DauMgr][rpc_dau_report] lobby:{} added:{} total:{}", payload.name, count, OnlineStat.user_count(self.stat))
    end
end

--接收 lobby 上报的 CCU
function DauMgr:rpc_ccu_report(session, payload)
    if not payload or not payload.id then
        log_err("[DauMgr][rpc_ccu_report] invalid payload!")
        return
    end
    --标签按名称排序, 与 prometheus 输出顺序保持一致
    local labels = {
        { "cluster", tostring(payload.cluster or quanta.cluster) },
        { "host", tostring(payload.host or "") },
        { "lobby", tostring(payload.name or payload.id) },
        { "lobby_id", tostring(payload.id) },
        { "region", tostring(payload.region or quanta.region) },
        { "service", tostring(payload.service or "lobby") },
    }
    --超时判定使用 center 本地接收时间, 避免各节点时钟偏差
    OnlineStat.set_ccu(self.stat, payload.id, {
        value = payload.ccu or 0,
        labels = labels,
        time = quanta.now,
        name = payload.name,
    })
end

--指标样本快照
function DauMgr:snapshot()
    return OnlineStat.snapshot(self.stat, self:common_labels())
end

--周期任务: 跨天清零 + CCU 超时剔除
function DauMgr:on_check()
    self:roll_day(self:current_day())
    local removed = OnlineStat.cleanup_ccu(self.stat, quanta.now, CCU_TIMEOUT)
    if removed > 0 then
        log_info("[DauMgr][on_check] cleanup timeout ccu:{}", removed)
    end
end

--跨天处理: 归档当日数据并清零二级缓存
function DauMgr:roll_day(day)
    if day <= self.day then
        return false
    end
    log_info("[DauMgr][roll_day] day turn: {} -> {}", self.day, day)
    self:archive(self.day)
    OnlineStat.clear_users(self.stat)
    self.day = day
    --新的一天可能已有落盘数据(重启后恢复), 重新载入
    self:load_persist()
    return true
end

--持久化: 追加写入当日用户明细
function DauMgr:persist_users(users)
    if PERSIST <= 0 or not users or #users == 0 then
        return false
    end
    return self.store:append_users(self.day, users)
end

--恢复当日持久化数据
function DauMgr:load_persist()
    if PERSIST <= 0 then
        return 0
    end
    local users = self.store:load_users(self.day)
    if not users or #users == 0 then
        return 0
    end
    local _, count = OnlineStat.add_users(self.stat, users)
    if count > 0 then
        log_info("[DauMgr][load_persist] restore dau users:{} day:{}", count, self.day)
    end
    return count
end

--归档当日数据(用户明细本身按天分文件, 天然归档; 此处只补写计数并清理过期文件)
function DauMgr:archive(day)
    if PERSIST <= 0 then
        return false
    end
    local count = OnlineStat.user_count(self.stat)
    self.store:save_count(day, count)
    self.store:cleanup(KEEP_DAYS, self:current_day())
    log_info("[DauMgr][archive] archive day:{} dau:{}", day, count)
    return true
end

--当日 DAU 数值
function DauMgr:get_dau()
    return OnlineStat.user_count(self.stat)
end

--全服在线总数
function DauMgr:get_ccu()
    return OnlineStat.ccu_total(self.stat)
end

quanta.dau_mgr = DauMgr()

return DauMgr
