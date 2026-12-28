-- robot.lua
local otime         = os.time
local lformat       = log.format
local log_err       = logger.err
local log_debug     = logger.debug
local qfailed       = quanta.failed
local tinsert       = table.insert
local sname2sid     = service.name2sid
local guid_string   = luakit.guid_string
local add_monitor   = logger.add_monitor
local del_monitor   = logger.remove_monitor

local RobotCase     = import("robot/robot_case.lua")
local TcpClient     = import("network/tcp_client.lua")

local event_mgr     = quanta.get("event_mgr")
local thread_mgr    = quanta.get("thread_mgr")
local protobuf_mgr  = quanta.get("protobuf_mgr")

local RELAY_SELF    = luabus.relay_type.SELF
local RELAY_SERVICE = luabus.relay_type.SERVICE

local Robot = class()
local prop = property(Robot)
prop:reader("client", nil)          --client
prop:reader("open_id", nil)         --open_id
prop:reader("cur_case", nil)        --cur_case
prop:reader("next_case", nil)       --next_case
prop:reader("device_id", nil)       --device_id
prop:reader("relay_type", nil)      --relay_type
prop:reader("interval", 1000)       --interval
prop:reader("target_id", 0)         --target_id
prop:reader("running", false)       --running
prop:reader("press", false)         --press
prop:reader("debug", false)         --debug
prop:reader("variables", {})        --variables
prop:reader("messages", {})         --messages
prop:reader("msghooks", {})         --msghooks
prop:reader("states", {})           --states
prop:reader("logs", {})             --logs

function Robot:__init(open_id, params, press)
    self.press = press
    self.open_id = open_id
    self.relay_type = RELAY_SELF
    self.device_id = guid_string()
    --将params中的参数赋值给variables
    for _, param in pairs(params) do
        if param.type == "number" then
            self.variables[param.key] = tonumber(param.value)
        else
            self.variables[param.key] = param.value
        end
    end
    event_mgr:listen_trigger(self, "on_recv_tcp_message")
end

function Robot:connect(ip, port)
    if self.client then
        self.client:close()
    end
    self.client = TcpClient(ip, port)
    local ok, res = self.client:connect()
    if ok then
        self.client:start()
    end
    return ok, res
end

function Robot:change_service(service)
    self.relay_type = RELAY_SERVICE
    self.target_id = sname2sid(service)
end

--检查错误码
function Robot:check_callback(ok, res)
    if not res then
        return ok
    end
    if qfailed(res.error_code, ok) then
        return true
    end
    return false
end

function Robot:run_case(case)
    self.next_case = case
end

function Robot:mount_node(data)
    if self.cur_case then
        return self.cur_case:mount_node(data)
    end
end

function Robot:create_case_by_data(data)
    local case = RobotCase(self)
    if case:load_data(data) then
        return case
    end
    log_err("[Robot][create_case] load case {} failed!", data)
end

function Robot:create_case(name)
    local case = RobotCase(self)
    if case:load(name) then
        return case
    end
    log_err("[Robot][create_case] load case {} failed!", name)
end

function Robot:startup(case, interval, debug)
    if case then
        self:run_case(case)
    end
    self.debug = debug or false
    self.interval = interval or 1000
    if not self.running then
        self.running = true
        add_monitor(self)
        thread_mgr:fork(function()
            while self.running do
               self:on_update()
            end
        end)
    end
end

function Robot:destroy()
    if self.client then
        self.client:close()
    end
    if self.cur_case then
        self.cur_case:destroy()
    end
    log_debug("Robot destroy: {}", self.open_id)
    del_monitor(self)
    self.msghooks = {}
    self.running = false
end

function Robot:stop_case()
    self.cur_case = nil
end

function Robot:on_update()
    if self.next_case then
        self.cur_case = self.next_case
        self.next_case = nil
    end
    local interval = self.interval
    if self.cur_case then
        self.cur_case:update()
        if (not self.debug) and self.cur_case.parent then
            --非调试模型加速子case执行
            interval = 100
        end
    end
    thread_mgr:sleep(interval)
end

function Robot:assert(condition, error, ...)
    assert(condition, lformat(error, ...))
end

function Robot:error(error, ...)
    assert(false, lformat(error, ...))
end

function Robot:register_hook(cmd_id, hook)
    self.msghooks[cmd_id] = hook
end

function Robot:on_recv_tcp_message(message)
    local hook = self.msghooks[message.cmd_id]
    if hook then
        hook(message.request)
    end
    self:push_message(message.cmd_id, message.request)
end

function Robot:collect_log(msg, lvl)
    self:push_log(msg, lvl)
end

function Robot:push_message(cmd_id, data)
    if (not self.press) and cmd_id ~= 1001 and cmd_id ~= 1002 then
        tinsert(self.messages, {cmd_id = cmd_id, data = data, time = otime() })
    end
end

function Robot:push_state(node, state, err)
    if not self.press then
        tinsert(self.states, {case = node.case.name, node = node.name, id = node.id, state = state, err = err })
    end
end

function Robot:push_log(log, lvl)
    if not self.press then
        tinsert(self.logs, {log = log, time = otime(), lvl = lvl })
    end
end

function Robot:fetch_messages()
    local messages = self.messages
    self.messages = {}
    return messages
end

function Robot:fetch_states()
    local states = self.states
    self.states = {}
    return states
end

function Robot:fetch_logs()
    local logs = self.logs
    self.logs = {}
    return logs
end

function Robot:send(cmdid, data)
    if self.client then
        if type(cmdid) == "string" then
            cmdid = protobuf_mgr:msg_id(cmdid)
        end
        self:push_message(cmdid, data)
        return self.client:send(cmdid, data, self.relay_type, self.target_id)
    end
end

function Robot:call(cmdid, data)
    if self.client then
        if type(cmdid) == "string" then
            cmdid = protobuf_mgr:msg_id(cmdid)
        end
        self:push_message(cmdid, data)
        return self.client:call(cmdid, data, self.relay_type, self.target_id)
    end
    return false
end

-- 等待NTF命令或者非RPC命令
function Robot:wait(cmdid, time)
    if self.client then
        if type(cmdid) == "string" then
            cmdid = protobuf_mgr:msg_id(cmdid)
        end
        return self.client:wait(cmdid, time)
    end
    return false
end

-- 连接成回调
function Robot:on_socket_connect(client)
    log_debug("[Robot][on_socket_connect] {}-{}-{}", self.open_id, client.ip, client.port)
end

-- 连接关闭回调
function Robot:on_socket_error(client, token, err)
    log_debug("[Robot][on_socket_error] {}, err:{}, {}-{}", self.open_id, err, client.ip, client.port)
end

return Robot
