-- login_gm.lua
import("agent/center_agent.lua")

local log_info      = logger.info

local login_dao     = quanta.get("login_dao")
local login_mgr     = quanta.get("login_mgr")
local thread_mgr    = quanta.get("thread_mgr")
local center_agent  = quanta.get("center_agent")

local GLOBAL        = quanta.enum("GMType", "GLOBAL")

local LoginGM = singleton()

function LoginGM:__init()
    self:register()
end

--注册GM指令
function LoginGM:register()
    local cmd_list = {
        {
            name = "add_white_list",
            gm_type = GLOBAL,
            group = "运维",
            desc = "添加白名单",
            args = "open_id|string",
            example = "add_white_list 10001",
            tip = "示例中, 10001为玩家openid"
        },
        {
            name = "del_white_list",
            gm_type = GLOBAL,
            group = "运维",
            desc = "删除白名单",
            args = "open_id|string",
            example = "del_white_list 10001",
            tip = "示例中, 10001为玩家openid"
        },
        {
            name = "add_black_list",
            gm_type = GLOBAL,
            group = "运维",
            desc = "添加黑名单",
            args = "open_id|string",
            example = "add_black_list 10001",
            tip = "示例中, 10001为玩家openid"
        },
        {
            name = "del_black_list",
            gm_type = GLOBAL,
            group = "运维",
            desc = "删除黑名单",
            args = "open_id|string",
            example = "del_black_list 10001",
            tip = "示例中, 10001为玩家openid"
        },
        {
            name = "add_active_code",
            gm_type = GLOBAL,
            group = "运维",
            desc = "添加激活码",
            args = "code|string",
            example = "add_active_code ABC123",
            tip = "示例中, ABC123为激活码"
        },
        {
            name = "del_Active_code",
            gm_type = GLOBAL,
            group = "运维",
            desc = "删除激活码",
            args = "code|string",
            example = "del_Active_code ABC123",
            tip = "示例中, ABC123为激活码"
        },
        {
            name = "sync_devops",
            gm_type = GLOBAL,
            group = "运维",
            desc = "立即同步运维数据",
            args = "",
            example = "sync_devops",
            tip = "立即从DB同步白名单/黑名单/激活码"
        },
    }
    --注册GM
    center_agent:insert_command(cmd_list)
    --初始化监听事件
    for _, cmd in ipairs(cmd_list) do
        center_agent:listen_event(self, cmd.name)
    end
end

--触发立即同步
function LoginGM:trigger_sync()
    thread_mgr:fork(function()
        login_mgr:sync_restricts()
    end)
end

--添加白名单
function LoginGM:add_white_list(open_id)
    log_info("[LoginGM][add_white_list] open_id:{}", open_id)
    if not login_dao:add_white_list(open_id) then
        return "failed"
    end
    self:trigger_sync()
    return "success"
end

--删除白名单
function LoginGM:del_white_list(open_id)
    log_info("[LoginGM][del_white_list] open_id:{}", open_id)
    if not login_dao:del_white_list(open_id) then
        return "failed"
    end
    self:trigger_sync()
    return "success"
end

--添加黑名单
function LoginGM:add_black_list(open_id)
    log_info("[LoginGM][add_black_list] open_id:{}", open_id)
    if not login_dao:add_black_list(open_id) then
        return "failed"
    end
    self:trigger_sync()
    return "success"
end

--删除黑名单
function LoginGM:del_black_list(open_id)
    log_info("[LoginGM][del_black_list] open_id:{}", open_id)
    if not login_dao:del_black_list(open_id) then
        return "failed"
    end
    self:trigger_sync()
    return "success"
end

--添加激活码
function LoginGM:add_active_code(code)
    log_info("[LoginGM][add_active_code] code:{}", code)
    if not login_dao:add_activate_code(code) then
        return "failed"
    end
    self:trigger_sync()
    return "success"
end

--删除激活码
function LoginGM:del_Active_code(code)
    log_info("[LoginGM][del_Active_code] code:{}", code)
    if not login_dao:del_activate_code(code) then
        return "failed"
    end
    self:trigger_sync()
    return "success"
end

--立即同步运维数据
function LoginGM:sync_devops()
    log_info("[LoginGM][sync_devops] trigger sync restricts")
    self:trigger_sync()
    return "success"
end

-- export
quanta.login_gm = LoginGM()

return LoginGM
