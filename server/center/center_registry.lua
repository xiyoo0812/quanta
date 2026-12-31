--center_registry.lua

local RpcServer     = import("network/rpc_server.lua")

local tsort         = table.sort
local hash_code     = luakit.hash_code
local log_info      = logger.info
local log_debug     = logger.debug

local event_mgr     = quanta.get("event_mgr")

local RegistryMgr = singleton()
local prop = property(RegistryMgr)
prop:reader("host", nil)
prop:reader("port", 0)
prop:reader("rpc_server", nil)
prop:reader("service_list", {})
prop:reader("watcher_list", {})
prop:reader("clients", {})       -- map<serv_name, map<token, RpcClient>>

function RegistryMgr:__init()
    --创建rpc服务器(接收各节点注册)
    local ip, port = environ.addr("QUANTA_DISCOVER_HOST")
    local server = RpcServer(self, ip, port)
    self.rpc_server = server
    self.port = server.port
    self.host = ip
    --加载服务发现
    self:load_registry()
end

function RegistryMgr:load_registry()
    --监听事件
    event_mgr:listen_event(self, "rpc_watch_service")
    event_mgr:listen_event(self, "rpc_router_connected")
    --梳理服务
    for _, service_name in pairs(service.services()) do
        self.watcher_list[service_name] = {}
        self.service_list[service_name] = {}
    end
end

function RegistryMgr:on_client_accept(client)
end

function RegistryMgr:on_client_register(client, node)
    local token = client.token
    local serv_name = node.service_name
    local services = self.service_list[serv_name]
    log_debug("[RegistryMgr][on_client_register] node:{}, token: {}", node, token)
    if not services then
        return
    end
    services[token] = node
    if serv_name == "router" then
        self.rpc_server:unservicecast(serv_name, "rpc_service_ready", serv_name, { node })
    else
        local routers = self.service_list["router"]
        if next(routers) then
            self.rpc_server:send(client, "rpc_service_ready", "router", routers)
        end
    end
end

-- 会话关闭回调
function RegistryMgr:on_client_error(client, token, err)
    local serv_name = client.service_name
    local services = self.service_list[serv_name]
    log_info("[RegistryMgr][on_client_error] node:{}, token:{}", client.name, token)
    if not services or not services[token] then
        return
    end
    --清理观察的服务
    for _, watchers in pairs(self.watcher_list) do
        watchers[token] = nil
    end
    local node = services[token]
    services[token] = nil
    --通知各模块：节点已下线（指标管理器据此清理该节点的指标）
    event_mgr:notify_trigger("on_service_node_closed", node)
    if serv_name == "router" then
        self.rpc_server:unservicecast(serv_name, "rpc_service_close", node)
    else
        local watchers = self.watcher_list[serv_name] or {}
        self.rpc_server:groupecast(watchers, "rpc_service_close", node)
    end
end

-- 路由器连接成功
function RegistryMgr:rpc_router_connected(client)
    log_debug("[RegistryMgr][rpc_router_connected] node:{}", client.name)
    local serv_name = client.service_name
    local services = self.service_list[serv_name]
    if services then
        local token = client.token
        local node = services[token]
        local watchers = self.watcher_list[serv_name] or {}
        self.rpc_server:groupecast(watchers, "rpc_service_ready", serv_name, { node })
    end
end

function RegistryMgr:rpc_watch_service(client, serv_name)
    log_info("[RegistryMgr][rpc_watch_service] node:{}, watch:{}", client.name, serv_name)
    local watchers = self.watcher_list[serv_name]
    if not watchers then
        return
    end
    watchers[client.token] = true
    --发送当前的所有节点
    local services = self.service_list[serv_name]
    if next(services) then
        self.rpc_server:send(client, "rpc_service_ready", serv_name, services)
    end
end

--按token获取节点连接(供直发使用)
function RegistryMgr:get_client(token)
    return self.rpc_server:get_client(token)
end

--按服务名获取所有节点
function RegistryMgr:get_nodes(serv_name)
    return self.service_list[serv_name] or {}
end

--按token获取节点元数据
function RegistryMgr:get_node(token)
    for _, services in pairs(self.service_list) do
        local node = services[token]
        if node then
            return node
        end
    end
end

--查找服务的master节点(索引最小者)
function RegistryMgr:master_token(serv_name)
    local services = self.service_list[serv_name]
    if not services then
        return nil
    end
    local master_id, master_token
    for token, node in pairs(services) do
        if not master_id or node.id < master_id then
            master_id, master_token = node.id, token
        end
    end
    return master_token
end

--按hash_key选择服务的某个节点
function RegistryMgr:hash_token(serv_name, hash_key)
    local services = self.service_list[serv_name]
    if not services then
        return nil
    end
    local tokens = {}
    for token in pairs(services) do
        tokens[#tokens + 1] = token
    end
    local count = #tokens
    if count == 0 then
        return nil
    end
    tsort(tokens, function(a, b) return services[a].id < services[b].id end)
    return tokens[hash_code(hash_key, count)]
end

--按节点id查找连接token
function RegistryMgr:token_by_id(quanta_id)
    for _, services in pairs(self.service_list) do
        for token, node in pairs(services) do
            if node.id == quanta_id then
                return token
            end
        end
    end
end

--向节点直发RPC(不经router, 复用节点注册上来的连接)
--节点侧 RpcClient 对非router连接用原路返回回执, 因此可以拿到返回值
function RegistryMgr:call_node(token, rpc, ...)
    local client = self.rpc_server:get_client(token)
    if not client then
        return false, "node not connect!"
    end
    return self.rpc_server:call(client, rpc, ...)
end

--向节点发送RPC(不需回执)
function RegistryMgr:send_node(token, rpc, ...)
    local client = self.rpc_server:get_client(token)
    if not client then
        return false, "node not connect!"
    end
    return self.rpc_server:send(client, rpc, ...)
end

--按节点id直发RPC
function RegistryMgr:call_node_id(quanta_id, rpc, ...)
    local token = self:token_by_id(quanta_id)
    if not token then
        return false, "node not found!"
    end
    return self:call_node(token, rpc, ...)
end

--向服务的master节点直发RPC
function RegistryMgr:call_service(serv_name, rpc, ...)
    local token = self:master_token(serv_name)
    if not token then
        return false, "no service node!"
    end
    return self:call_node(token, rpc, ...)
end

--按hash向服务节点直发RPC
function RegistryMgr:call_service_hash(serv_name, hash_key, rpc, ...)
    local token = self:hash_token(serv_name, hash_key)
    if not token then
        return false, "no service node!"
    end
    return self:call_node(token, rpc, ...)
end

--向服务所有节点广播RPC(不经router)
function RegistryMgr:broadcast_service(serv_name, rpc, ...)
    local services = self.service_list[serv_name]
    if not services or not next(services) then
        return false, "no service node!"
    end
    local cnt = 0
    for token in pairs(services) do
        local client = self.rpc_server:get_client(token)
        if client then
            self.rpc_server:send(client, rpc, ...)
            cnt = cnt + 1
        end
    end
    return cnt > 0
end

--向所有已注册节点广播RPC(无需中转的协议, 如停机)
function RegistryMgr:broadcast_all(rpc, ...)
    self.rpc_server:broadcast(rpc, ...)
end

quanta.registry_mgr = RegistryMgr()

return RegistryMgr
