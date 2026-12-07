--clickhouse_mgr.lua
local log_err       = logger.err

local event_mgr     = quanta.get("event_mgr")

local SUCCESS       = quanta.enum("KernCode", "SUCCESS")
local MYSQL_FAILED  = quanta.enum("KernCode", "MYSQL_FAILED")

local ClickHouseMgr = singleton()
local prop = property(ClickHouseMgr)
prop:reader("clickhouse_db", nil)   --clickhouse_db

function ClickHouseMgr:__init()
    local funcs = { "query", "prepare", "execute" }
    for _, func in ipairs(funcs) do
        --定义函数
        local func_name = "rpc_clickhouse_" .. func
        ClickHouseMgr[func_name] = function(this, session, ...)
            return ClickHouseMgr[func](this, ...)
        end
        -- 注册事件
        event_mgr:listen_event(self, func_name)
    end
    self:setup()
end

--初始化
function ClickHouseMgr:setup()
    local MysqlDB = import("driver/mysql.lua")
    local driver = environ.driver("QUANTA_CLICKHOUSE_URL")
    self.clickhouse_db = MysqlDB(driver)
end

function ClickHouseMgr:query(primary_id, sql)
    local clickhouse_db = self.clickhouse_db
    if clickhouse_db and clickhouse_db:set_executer(primary_id) then
        local ok, res_oe = clickhouse_db:query(sql)
        if not ok then
            log_err("[ClickHouseMgr][query] query {} failed, because: {}", sql, res_oe)
        end
        return ok and SUCCESS or MYSQL_FAILED, res_oe
    end
    return MYSQL_FAILED, "clickhouse db not exist"
end

function ClickHouseMgr:execute(primary_id, stmt, ...)
    local clickhouse_db = self.clickhouse_db
    if clickhouse_db and clickhouse_db:set_executer(primary_id) then
        local ok, res_oe = clickhouse_db:execute(stmt, ...)
        if not ok then
            log_err("[ClickHouseMgr][execute] execute {} failed, because: {}", stmt, res_oe)
        end
        return ok and SUCCESS or MYSQL_FAILED, res_oe
    end
    return MYSQL_FAILED, "clickhouse db not exist"
end

function ClickHouseMgr:prepare(stmt, sql)
    local clickhouse_db = self.clickhouse_db
    if clickhouse_db and clickhouse_db:set_executer() then
        local ok, res_oe = clickhouse_db:prepare(stmt, sql)
        if not ok then
            log_err("[ClickHouseMgr][prepare] prepare {} failed, because: {}", sql, res_oe)
        end
        return ok and SUCCESS or MYSQL_FAILED, res_oe
    end
    return MYSQL_FAILED, "clickhouse db not exist"
end

quanta.clickhouse = ClickHouseMgr()

return ClickHouseMgr
