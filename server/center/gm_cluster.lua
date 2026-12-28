--gm_cluster.lua

local log_err           = logger.err
local make_sid          = service.make_sid
local guid_index        = luakit.guid_index

local center_mgr        = quanta.get("center_mgr")
local registry_mgr      = quanta.get("registry_mgr")

local GLOBAL            = quanta.enum("GMType", "GLOBAL")
local SYSTEM            = quanta.enum("GMType", "SYSTEM")
local SERVICE           = quanta.enum("GMType", "SERVICE")
local HASHKEY           = quanta.enum("GMType", "HASHKEY")
local PLAYER            = quanta.enum("GMType", "PLAYER")

local GM_Cluster = singleton()

function GM_Cluster:__init()
    --注册GM Handler
    center_mgr:register_handler(GLOBAL, self, "exec_global_cmd")
    center_mgr:register_handler(SYSTEM, self, "exec_system_cmd")
    center_mgr:register_handler(PLAYER, self, "exec_player_cmd")
    center_mgr:register_handler(HASHKEY, self, "exec_hashkey_cmd")
    center_mgr:register_handler(SERVICE, self, "exec_service_cmd")
end

--服务sid转服务名
local function sid2name(service_id)
    return service.sid2name(service_id)
end

--统一把(ok, res)转换成GM返回结构
--节点侧 rpc_command_execute 返回 (code, res), 经 RpcServer:call 得到 (true, code, res)
local function pack_result(ok, code, res, tag)
    if not ok then
        log_err("[GM_Cluster][%s] call failed: %s", tag, tostring(code))
        return { code = 1, msg = code }
    end
    return { code = code or 0, msg = res }
end

-------------------------------------------------------------------------
--GLOBAL command: 发往服务的master节点
function GM_Cluster:exec_global_cmd(service_id, cmd_name, ...)
    local serv_name = sid2name(service_id)
    local ok, code, res = registry_mgr:call_service(serv_name, "rpc_command_execute", cmd_name, ...)
    return pack_result(ok, code, res, "exec_global_cmd")
end

--system command: 按业务id定位到具体节点
function GM_Cluster:exec_system_cmd(service_id, cmd_name, target_id, ...)
    local index = guid_index(target_id)
    local quanta_id = make_sid(service_id, index)
    local ok, code, res = registry_mgr:call_node_id(quanta_id, "rpc_command_execute", cmd_name, target_id, ...)
    return pack_result(ok, code, res, "exec_system_cmd")
end

--service command: 广播到服务的所有节点
function GM_Cluster:exec_service_cmd(service_id, cmd_name, ...)
    local serv_name = sid2name(service_id)
    local ok, res = registry_mgr:broadcast_service(serv_name, "rpc_command_execute", cmd_name, ...)
    if not ok then
        log_err("[GM_Cluster][exec_service_cmd] failed! cmd_name={},res={}", cmd_name, res)
        return { code = 1, msg = res }
    end
    return { code = 0, msg = "success" }
end

--hash command: 按hash_key选择节点
function GM_Cluster:exec_hashkey_cmd(service_id, cmd_name, target_id, ...)
    local serv_name = sid2name(service_id)
    local ok, code, res = registry_mgr:call_service_hash(serv_name, target_id, "rpc_command_execute", cmd_name, target_id, ...)
    return pack_result(ok, code, res, "exec_hashkey_cmd")
end

--player command: player_id=0时发往master, 否则按玩家id投递到对应节点
function GM_Cluster:exec_player_cmd(service_id, cmd_name, player_id, ...)
    if player_id == 0 then
        return self:exec_global_cmd(service_id, cmd_name, player_id, ...)
    end
    local serv_name = sid2name(service_id)
    local ok, code, res = registry_mgr:call_service_hash(serv_name, player_id, "rpc_command_execute", cmd_name, player_id, ...)
    return pack_result(ok, code, res, "exec_player_cmd")
end

quanta.gm_Cluster = GM_Cluster()

return GM_Cluster
