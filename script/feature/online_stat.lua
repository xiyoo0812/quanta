--online_stat.lua
--在线统计纯逻辑(无IO/无定时器/无全局状态, 便于单测)
--1. DAU 用户集合: 当日活跃用户去重集合, 每日清零
--   - lobby 侧作为一级缓存(本 lobby 当日已登录玩家 userid)
--   - center 侧作为二级缓存(全服当日已登录玩家 userid)
--   两端共用同一套去重语义, 保证 lobby 与 center 的口径一致
--2. CCU 明细表: 按 lobby 记录在线人数与标识, 支持心跳超时剔除

local tsort         = table.sort

local OnlineStat   = {}

--新建统计对象
function OnlineStat.new()
    return { users = {}, count = 0, ccus = {} }
end

--是否已存在用户
function OnlineStat.has_user(stat, user_id)
    return stat.users[user_id] == true
end

--加入用户集合(去重)
--返回: 新增用户数组, 新增数量
function OnlineStat.add_users(stat, users)
    local added, count = {}, 0
    for _, user_id in ipairs(users or {}) do
        if user_id and user_id ~= "" and not stat.users[user_id] then
            stat.users[user_id] = true
            added[#added + 1] = user_id
            count = count + 1
        end
    end
    stat.count = stat.count + count
    return added, count
end

--清空用户集合(每日清零)
function OnlineStat.clear_users(stat)
    stat.users = {}
    stat.count = 0
    return true
end

--当日用户数
function OnlineStat.user_count(stat)
    return stat.count
end

--当日用户列表(有序)
function OnlineStat.user_list(stat)
    local users = {}
    for user_id in pairs(stat.users) do
        users[#users + 1] = user_id
    end
    tsort(users)
    return users
end

--设置 lobby 在线人数
--info: { value = 人数, labels = 标签数组, time = 上报时间 }
function OnlineStat.set_ccu(stat, key, info)
    stat.ccus[key] = info
    return true
end

--移除 lobby(下线或超时)
function OnlineStat.remove_ccu(stat, key)
    if stat.ccus[key] then
        stat.ccus[key] = nil
        return true
    end
    return false
end

--全服在线总数
function OnlineStat.ccu_total(stat)
    local total = 0
    for _, info in pairs(stat.ccus) do
        total = total + (info.value or 0)
    end
    return total
end

--lobby 明细列表(按 key 排序, 保证输出稳定)
function OnlineStat.ccu_list(stat)
    local keys = {}
    for key in pairs(stat.ccus) do
        keys[#keys + 1] = key
    end
    tsort(keys)
    local list = {}
    for _, key in ipairs(keys) do
        list[#list + 1] = stat.ccus[key]
    end
    return list
end

--清理心跳超时的 lobby
--now: 当前秒级时间, timeout: 超时秒数(<=0 表示不清理)
function OnlineStat.cleanup_ccu(stat, now, timeout)
    if not timeout or timeout <= 0 then
        return 0
    end
    local removed = 0
    for key, info in pairs(stat.ccus) do
        if now - (info.time or 0) > timeout then
            stat.ccus[key] = nil
            removed = removed + 1
        end
    end
    return removed
end

--生成指标样本
--labels: dau / ccu_total 的公共标签数组
function OnlineStat.snapshot(stat, labels)
    local samples = {}
    local common = labels or {}
    samples[#samples + 1] = { name = "dau", kind = "gauge", labels = common, value = stat.count }
    for _, info in ipairs(OnlineStat.ccu_list(stat)) do
        samples[#samples + 1] = { name = "ccu", kind = "gauge", labels = info.labels or {}, value = info.value or 0 }
    end
    samples[#samples + 1] = { name = "ccu_total", kind = "gauge", labels = common, value = OnlineStat.ccu_total(stat) }
    return samples
end

return OnlineStat
