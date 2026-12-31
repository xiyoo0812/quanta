--dau_store.lua
--center 侧 DAU 文件持久化
--
--【选型说明】为什么用文件而不是 DB
--1. center 进程配置为 QUANTA_DISCOVER=0 / QUANTA_ROUTER=0, 不加载 router_mgr,
--   因此 mongo_proxy / redis_proxy 在 center 内不可用; 若要落 DB, 只能经
--   registry_mgr:call_service("mongo", "rpc_mongo_insert", ...) 走网络 RPC 到 mongo 节点,
--   等于把 DAU 写入的可用性绑到 mongo 集群上, 额外引入一个故障域与一次 RTT,
--   而 DAU 是每分钟批量写入, 写放大与重试成本都明显。
--2. DAU 的数据特性天然适合文件: 一个自然日一个集合, 次日整体清零, 只需要保留最近若干天,
--   单文件即可承载(每行一个 userid), 不需要表结构、索引与事务。
--3. 文件方案零外部依赖: center 无需额外端口或中间件即可在重启后恢复当日 DAU,
--   避免"center 重启导致 DAU 归零"的统计断层。
--4. 文件方案的代价: 无法在多个 center 实例间共享同一份 DAU(需保证 center 单实例或按实例分目录),
--   也不适合长周期多维分析。该场景可另开归档通道写 DB, 但不作为 DAU 实时口径的依赖。
--
--目录布局(默认 ./data/dau/):
--   dau.<day_id>.txt   当日活跃用户明细(增量追加, 允许重复, 读取时去重)
--   dau.<day_id>.cnt   当日活跃用户总数(归档用)
--   day_id = year * 1000 + yday, 单调递增, 天然按天分文件即历史归档

local sformat       = string.format
local tconcat       = table.concat
local log_info      = logger.info
local log_err       = logger.err

local DEFAULT_DIR   = "./data/dau/"
--文件名模板
local USER_PATTERN  = "^dau%.(%d+)%.txt$"
local COUNT_FILE    = ".cnt"

local DauStore = class()
local prop = property(DauStore)
prop:reader("dir", nil)            --持久化目录

function DauStore:__init(dir)
    self.dir = dir or environ.get("QUANTA_DAU_STORE_PATH") or DEFAULT_DIR
end

--确保目录存在
function DauStore:ensure_dir()
    if not stdfs.exists(self.dir) then
        local ok = stdfs.mkdir(self.dir)
        if not ok then
            log_err("[DauStore][ensure_dir] mkdir failed: {}", self.dir)
            return false
        end
    end
    return true
end

--当日用户明细文件路径
function DauStore:user_file(day_id)
    return tostring(stdfs.append(self.dir, sformat("dau.%d.txt", day_id)))
end

--当日计数文件路径
function DauStore:count_file(day_id)
    return tostring(stdfs.append(self.dir, sformat("dau.%d%s", day_id, COUNT_FILE)))
end

--读取当日用户明细
function DauStore:load_users(day_id)
    local text = quanta.read_file(self:user_file(day_id))
    if not text then
        return {}
    end
    local users = {}
    for line in text:gmatch("[^\r\n]+") do
        local user_id = line:match("^%s*(.-)%s*$")
        if user_id ~= "" then
            users[#users + 1] = user_id
        end
    end
    return users
end

--追加用户到当日明细文件
function DauStore:append_users(day_id, users)
    if not users or #users == 0 then
        return true
    end
    if not self:ensure_dir() then
        return false
    end
    local path = self:user_file(day_id)
    local file = io.open(path, "ab")
    if not file then
        log_err("[DauStore][append_users] open failed: {}", path)
        return false
    end
    local parts = {}
    for i, user_id in ipairs(users) do
        parts[i] = user_id .. "\n"
    end
    file:write(tconcat(parts))
    file:close()
    return true
end

--写入当日计数
function DauStore:save_count(day_id, count)
    if not self:ensure_dir() then
        return false
    end
    local path = self:count_file(day_id)
    local ok = quanta.write_file(path, sformat("%d\n", count or 0))
    if not ok then
        log_err("[DauStore][save_count] write failed: {}", path)
    end
    return ok
end

--读取当日计数
function DauStore:load_count(day_id)
    local text = quanta.read_file(self:count_file(day_id))
    if not text then
        return nil
    end
    return tonumber(text:match("%d+"))
end

--清理过期归档(保留 keep_days 天)
--返回清理的文件数
function DauStore:cleanup(keep_days, current_day)
    local keep = keep_days or 30
    local today = current_day
    if not today then
        local time = os.date("*t")
        today = time.year * 1000 + time.yday
    end
    if not stdfs.exists(self.dir) then
        return 0
    end
    local files = stdfs.dir(self.dir)
    if not files then
        return 0
    end
    local removed = 0
    for _, entry in pairs(files) do
        local name = stdfs.filename(entry.name)
        local day = name:match(USER_PATTERN)
        if day then
            local day_id = tonumber(day)
            if day_id and (today - day_id) > keep then
                local path = tostring(stdfs.append(self.dir, name))
                if stdfs.remove_file(path) then
                    removed = removed + 1
                end
                --计数文件一并清理
                local count_path = tostring(stdfs.append(self.dir, sformat("dau.%d%s", day_id, COUNT_FILE)))
                if stdfs.exists(count_path) then
                    stdfs.remove_file(count_path)
                end
            end
        end
    end
    if removed > 0 then
        log_info("[DauStore][cleanup] remove expired dau files:{}", removed)
    end
    return removed
end

return DauStore
