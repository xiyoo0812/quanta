--center_agent.lua

local RpcClient     = import("network/rpc_client.lua")

local signal_quit   = signal.quit
local env_addr      = environ.addr
local log_err       = logger.err
local log_warn      = logger.warn
local log_info      = logger.info
local log_debug     = logger.debug

local log_filter    = logger.filter
local qfailed       = quanta.failed
local shotfix       = signal.hotfix

local event_mgr     = quanta.get("event_mgr")
local thread_mgr    = quanta.get("thread_mgr")

local SUCCESS       = quanta.enum("KernCode", "SUCCESS")
local LOGIC_FAILED  = quanta.enum("KernCode", "LOGIC_FAILED")
local RPC_FAILED    = quanta.enum("KernCode", "RPC_FAILED")
local SECOND_MS     = quanta.enum("PeriodTime", "SECOND_MS")

local Listener      = import("basic/listener.lua")

local CenterAgent = singleton(Listener)
local prop = property(CenterAgent)
prop:reader("client", nil)
prop:reader("startup", false)
prop:reader("register", false)
prop:reader("watchers", {})
prop:accessor("command_list", {})

function CenterAgent:__init()
    --注册gm事件分发(原gm_agent)
    event_mgr:listen_event(self, "rpc_command_execute")
    --无集群环境时不建立连接
    if not environ.status("QUANTA_DISCOVER") then
        return
    end
    --创建到center的连接
    local ip, port = env_addr("QUANTA_DISCOVER_ADDR")
    self.client = RpcClient(self, ip, port)
    --注册事件
    event_mgr:listen_event(self, "rpc_service_ready")
    event_mgr:listen_event(self, "rpc_service_close")
    event_mgr:listen_event(self, "rpc_remote_message")
    event_mgr:listen_event(self, "rpc_service_hotfix")
    event_mgr:listen_event(self, "rpc_server_shutdown")
    event_mgr:listen_event(self, "rpc_set_logger_level")
    event_mgr:listen_event(self, "rpc_show_snapshot")
    --消息
    event_mgr:listen_trigger(self, "on_router_connected")
end

--连接建立: 注册自身节点并补订阅
function CenterAgent:on_router_connected()
    if not self.startup then
        self.startup = true
        self.client:call("rpc_router_connected")
        event_mgr:fire_frame("on_service_startup")
    end
end

----------------------------------------------------------------------
--服务发现(原discover_agent)
----------------------------------------------------------------------
--监听服务
function CenterAgent:watch_service(listener, service_name)
    if not self.watchers[service_name] then
        self.watchers[service_name] = {}
    end
    self.watchers[service_name][listener] = true
    if self.register and service_name ~= "router" then
        self.client:call("rpc_watch_service", service_name)
    end
end

-- 连接关闭回调
function CenterAgent:on_socket_error(client, token, err)
    log_info("[CenterAgent][on_socket_error]: connect lost!")
    self.register = false
    --通知各模块：与center的连接已断开（指标上报需重置基线，重连后补报）
    event_mgr:notify_trigger("on_center_disconnected")
end

-- 连接成回调
function CenterAgent:on_socket_connect(client)
    log_info("[CenterAgent][on_socket_connect]: connect center success!")
    client:register()
    self.register = true
    for service_name in pairs(self.watchers) do
        if service_name ~= "router" then
            self.client:call("rpc_watch_service", service_name)
        end
    end
    --上报本地GM指令表(center是注册中心, 不注册自己, 不会有center就绪事件)
    --延迟一帧再报, 确保本条注册消息已被center处理
    event_mgr:fire_frame(function()
        self:report_command()
    end)
end

--服务改变
function CenterAgent:rpc_service_ready(client, service_name, readys)
    local watchers = self.watchers[service_name]
    for _, info in pairs(readys) do
        log_info("[CenterAgent][rpc_service_ready]: node {}({}-{}) ready!", info.name, info.id, info.host)
        for listener in pairs(watchers or {}) do
            listener:on_service_ready(info.id, service_name, info)
        end
    end
end

function CenterAgent:rpc_service_close(client, node)
    log_info("[CenterAgent][rpc_service_close]: node {}({}-{}) close!", node.name, node.id, node.host)
    local watchers = self.watchers[node.service_name]
    for listener in pairs(watchers or {}) do
        listener:on_service_close(node.id, node.service_name, node)
    end
end

----------------------------------------------------------------------
--GM上报与执行(原gm_agent)
----------------------------------------------------------------------
--插入一条command
function CenterAgent:insert_command(command_list)
    for _, cmd in pairs(command_list) do
        self.command_list[cmd.name] = cmd
    end
end

--执行一条command, 字符串格式
function CenterAgent:execute_command(command)
    local ok, codeoe, res = self:call_center("rpc_execute_command", command)
    if ok then
        return ok, res
    end
    return false, codeoe
end

--执行一条command, table格式
function CenterAgent:execute_package(packet)
    local ok, codeoe, res = self:call_center("rpc_execute_packet", packet)
    if ok then
        return ok, res
    end
    return false, codeoe
end

--向center直发RPC(不经过router)
--这是其他服务与center通信的唯一通道
function CenterAgent:call_center(rpc, ...)
    if not self.client then
        return false, RPC_FAILED
    end
    local ok, code, res = self.client:call(rpc, ...)
    if not ok then
        log_err("[CenterAgent][call_center] rpc {} failed: code={}", rpc, code)
        return false, code
    end
    if qfailed(code) then
        return false, code
    end
    return true, code, res
end

--向center发送消息(不等待回执)
--用于指标上报等高频单向消息，避免阻塞业务协程
function CenterAgent:send_center(rpc, ...)
    if not self.client then
        return false
    end
    return self.client:send(rpc, ...)
end

--上报gm
function CenterAgent:report_command()
    local command_list = {}
    for _, cmd in pairs(self.command_list) do
        command_list[#command_list + 1] = cmd
    end
    local ok, code = self:call_center("rpc_register_command", command_list, quanta.service)
    if ok and code == SUCCESS then
        log_info("[CenterAgent][report_command] success!")
        return true
    end
    return false
end

-- 通知执行GM指令
function CenterAgent:rpc_command_execute(session, cmd_name, ...)
    log_info("[CenterAgent][rpc_command_execute]->cmd_name:{}", cmd_name)
    local ok, res = self:notify_event(cmd_name, ...)
    return ok and SUCCESS or LOGIC_FAILED, res
end

-- center就绪, 上报本地GM指令表
-- center就绪, 上报本地GM指令表
function CenterAgent:on_service_ready(id, service_name)
    --id是quanta节点id, 由它反查服务名
    local serv_name = service.sid2name(service.get_service(id))
    if serv_name ~= "center" then
        return
    end
    log_info("[CenterAgent][on_service_ready]->id:{}, service_name:{}", id, service_name)
    --上报gm列表(重试直到center可用)
    thread_mgr:success_call(SECOND_MS, function()
        return self:report_command()
    end, SECOND_MS)
end

----------------------------------------------------------------------
--远程控制(center下发)
----------------------------------------------------------------------
-- 停服
function CenterAgent:rpc_server_shutdown(client, reason)
    -- 关闭会话连接
    event_mgr:fire_frame(function()
        log_warn("[CenterAgent][rpc_server_shutdown]->service:{}", quanta.name)
        self.client:close()
        signal_quit()
    end)
    return { code = 0 }
end

--执行远程rpc消息
function CenterAgent:rpc_remote_message(client, rpc, data)
    if not rpc then
        return {code = RPC_FAILED, msg = "rpc is nil !"}
    end
    local ok, code, res = event_mgr:notify_event(rpc, client, data)
    if qfailed(code, ok) then
        log_err("[CenterAgent][rpc_remote_message] web_rpc faild: ok={}, ec={}", ok, code)
        return { code = ok and code or RPC_FAILED, msg = ok and "" or code}
    end
    return { code = 0, msg = res}
end

--热更新
function CenterAgent:rpc_service_hotfix(client)
    log_debug("[CenterAgent][rpc_service_hotfix]")
    shotfix()
end

function CenterAgent:rpc_set_logger_level(client, level)
    log_debug("[CenterAgent][rpc_set_logger_level] level: {}", level)
    log_filter(level)
end

function CenterAgent:rpc_show_snapshot(client)
    local snapshots = {}
    snapshots.object = class_review()
    snapshots.memory = collectgarbage("count")
    snapshots.co_wait = thread_mgr:wait_size()
    snapshots.co_idle = thread_mgr:idle_size()
    log_debug("[CenterAgent][rpc_show_snapshot] snapshots: {}", snapshots)
    --经rpc_remote_message中转时只需返回单值
    return SUCCESS, snapshots
end

quanta.center_agent = CenterAgent()

return CenterAgent
