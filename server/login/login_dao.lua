--login.lua
import("agent/mongo_proxy.lua")

local log_err       = logger.err
local qfailed       = quanta.failed
local makechan      = quanta.make_channel

local event_mgr     = quanta.get("event_mgr")
local store_mgr     = quanta.get("store_mgr")
local mongo_proxy   = quanta.get("mongo_proxy")
local protobuf_mgr  = quanta.get("protobuf_mgr")

local SUCCESS       = quanta.enum("KernCode", "SUCCESS")
local NAME_EXIST    = protobuf_mgr:error_code("LOGIN_PLAYER_NAME_EXIST")

local Account       = import("login/account.lua")

local LoginDao = singleton()

function LoginDao:__init()
end

function LoginDao:get_autoinc_id(user_id)
    local ok, player_id = store_mgr:get_autoinc_id()
    if not ok then
        log_err("[LoginDao][get_autoinc_id] user_id: {} get_autoinc_id failed! res: {}", user_id, player_id)
        return false
    end
    return true, SUCCESS, player_id
end

function LoginDao:check_name_exist(name)
    local ok, code, udata = mongo_proxy:find_one({ "player", { nick = name }, { nick = 1 } })
    if qfailed(code, ok) then
        log_err("[LoginDao][check_name_exist] name: {} find failed! code: {}, res: {}", name, code, udata)
        return false
    end
    return (udata ~= nil)
end

function LoginDao:create_player(open_id, player_id, data, region)
    local pdata = {
        region = region,
        nick = data.name,
        open_id = open_id,
        gender = data.gender,
        facade = data.facade,
        player_id = player_id,
        user_id = data.user_id,
        create_time = quanta.now
    }
    local ok, code, udata = mongo_proxy:insert({ "player", pdata })
    if qfailed(code, ok) then
        log_err("[LoginDao][create_player] player_id: {} create failed! code: {}, res: {}", player_id, code, udata)
        return false
    end
    return true
end

function LoginDao:check_player(user_id, name)
    --检查名称合法性
    local channel = makechan("check_name")
    channel:push(function()
        local check_ok, code, result_name = event_mgr:notify_event("on_safe_text", user_id, name)
        if qfailed(code, check_ok) then
            log_err("[LoginDao][check_player] user_id:{} ok:{} code:{} result_name:{}", user_id, check_ok, code, result_name)
        end
        return check_ok, code
    end)
    channel:push(function()
        if self:check_name_exist(name) then
            return false, NAME_EXIST
        end
        return true, SUCCESS
    end)
    channel:push(function()
        return self:get_autoinc_id(user_id)
    end)
    local ok, res = channel:execute()
    if ok then
        return ok, res[3]
    end
    return ok, res
end

function LoginDao:load_account(open_id)
    local account = Account(open_id)
    if not account:load() then
        return
    end
    return account
end

--账号数量
function LoginDao:account_count(channel)
    local ok, code, cur_num = mongo_proxy:count({"account", { channel = channel}})
    if qfailed(code, ok) then
        log_err("[LoginDao][account_limit] load account num failed! code: {}, res: {}", code, cur_num)
        return false
    end
    return true, cur_num
end

--查询白名单/黑名单
function LoginDao:find_lists(sync_time)
    local selector = { time = { ["$gt"] = sync_time } }
    local fields = { openid = 1, white = 1, black = 1, time = 1 }
    local ok, code, docs = mongo_proxy:find({ "limit_list", selector, fields, { time = 1 } })
    if qfailed(code, ok) then
        log_err("[LoginDao][find_lists] find failed! code: {}, res: {}", code, docs)
        return
    end
    return docs
end

--查询激活码已使用状态
function LoginDao:find_activate_codes(sync_time)
    local selector = { time = { ["$gt"] = sync_time } }
    local fields = { code = 1, openid = 1, time = 1 }
    local ok, code, docs = mongo_proxy:find({ "active_code", selector, fields, { time = 1 } })
    if qfailed(code, ok) then
        log_err("[LoginDao][find_activate_codes] find failed! code: {}, res: {}", code, docs)
        return
    end
    return docs
end

--添加白名单
function LoginDao:add_white_list(openid)
    local selector = { openid = openid }
    local update = { ["$set"] = { white = true, time = quanta.now_ms } }
    local ok, code, res = mongo_proxy:update({ "limit_list", update, selector, true })
    if qfailed(code, ok) then
        log_err("[LoginDao][add_white_list] openid: {} update failed! code: {}, res: {}", openid, code, res)
        return false
    end
    return true
end

--删除白名单
function LoginDao:del_white_list(openid)
    local selector = { openid = openid }
    local update = { ["$set"] = { white = false, time = quanta.now_ms } }
    local ok, code, res = mongo_proxy:update({ "limit_list", update, selector, false })
    if qfailed(code, ok) then
        log_err("[LoginDao][del_white_list] openid: {} update failed! code: {}, res: {}", openid, code, res)
        return false
    end
    return true
end

--添加黑名单
function LoginDao:add_black_list(openid)
    local selector = { openid = openid }
    local update = { ["$set"] = { black = true, time = quanta.now_ms } }
    local ok, code, res = mongo_proxy:update({ "limit_list", update, selector, true })
    if qfailed(code, ok) then
        log_err("[LoginDao][add_black_list] openid: {} update failed! code: {}, res: {}", openid, code, res)
        return false
    end
    return true
end

--删除黑名单
function LoginDao:del_black_list(openid)
    local selector = { openid = openid }
    local update = { ["$set"] = { black = false, time = quanta.now_ms } }
    local ok, code, res = mongo_proxy:update({ "limit_list", update, selector, false })
    if qfailed(code, ok) then
        log_err("[LoginDao][del_black_list] openid: {} update failed! code: {}, res: {}", openid, code, res)
        return false
    end
    return true
end

--添加激活码(openid为空表示未使用, time记录插入或最近更新时间)
function LoginDao:add_activate_code(code)
    local selector = { code = code }
    local update = { ["$set"] = { openid = "", time = quanta.now_ms } }
    local ok, rcode, res = mongo_proxy:update({ "active_code", update, selector, true })
    if qfailed(rcode, ok) then
        log_err("[LoginDao][add_activate_code] code: {} update failed! code: {}, res: {}", code, rcode, res)
        return false
    end
    return true
end

--删除激活码
function LoginDao:del_activate_code(code)
    local ok, rcode, res = mongo_proxy:delete({ "active_code", { code = code }, true })
    if qfailed(rcode, ok) then
        log_err("[LoginDao][del_activate_code] code: {} delete failed! code: {}, res: {}", code, rcode, res)
        return false
    end
    return true
end

--核销激活码: 校验与写库合并为一次条件更新($set), 原子完成防并发重复使用
function LoginDao:use_activate_code(code, open_id)
    local selector = { code = code, openid = "" }
    local update = { ["$set"] = { openid = open_id, time = quanta.now_ms } }
    local ok, rcode, res = mongo_proxy:update({ "active_code", update, selector, false })
    if qfailed(rcode, ok) then
        log_err("[LoginDao][use_activate_code] code: {} update failed! code: {}, res: {}", code, rcode, res)
        return false, "db_failed"
    end
    local matched = res and (res.n or res.nModified or 0) or 0
    if matched <= 0 then
        log_err("[LoginDao][use_activate_code] code: {} invalid or already used!", code)
        return false, "invalid"
    end
    return true
end

quanta.login_dao = LoginDao()

return LoginDao
