--login_mgr.lua
local trandom       = qtable.random
local log_warn      = logger.warn
local log_debug     = logger.debug
local tinsert       = table.insert

local discover      = quanta.get("discover")
local event_mgr     = quanta.get("event_mgr")
local config_mgr    = quanta.get("config_mgr")
local update_mgr    = quanta.get("update_mgr")
local thread_mgr    = quanta.get("thread_mgr")
local protobuf_mgr  = quanta.get("protobuf_mgr")

local http_client   = quanta.http_client()

local Deque         = import("container/deque.lua")

local LoginMgr = singleton()
local prop = property(LoginMgr)
prop:reader("regions", {})
prop:reader("services", {})
prop:reader("regions_index", {})
prop:reader("global", true)         -- 是否全球同服(QUANTA_GLOBAL)
prop:reader("admin_url", nil)       -- 管理后台区服列表地址

function LoginMgr:__init()
    -- 网络事件监听
    event_mgr:listen_event(self, "on_socket_error")
    event_mgr:listen_event(self, "on_socket_accept")
    -- cs协议监听
    protobuf_mgr:register(self, "NID_HEARTBEAT_REQ", "on_heartbeat_req")
    -- 读取环境变量
    self.global = environ.status("QUANTA_GLOBAL")
    if not self.global then
        -- 读取管理后台地址
        self.admin_url = environ.get("QUANTA_ADMIN_URL")
        if self.admin_url then
            -- 拉取区服列表
            thread_mgr:fork(self.pull_regions, nil, self)
            -- 注册每分钟事件
            update_mgr:attach_minute(self)
        else
            -- 加载配置
            self:load_regions()
        end
    end
end

function LoginMgr:load_regions()
    local conf_tab = config_mgr:init_table("region", "region")
    for _, conf in conf_tab:iterator() do
        tinsert(self.regions, conf)
        self.regions_index[conf.region] = true
    end
end

function LoginMgr:pack_servers(response)
    response.global = self.global
    if not self.global then
        response.servers = self.regions
    end
end

function LoginMgr:resolve_region(region)
    return self.regions[region]
end

function LoginMgr:on_minute()
    thread_mgr:fork(self.pull_regions, nil, self)
end

--观察服务
function LoginMgr:watch_service(serv_name)
    discover:watch_service(self, serv_name)
end

function LoginMgr:on_service_close(id, name, info)
    log_debug("[LoginMgr][on_service_close] node: {}-{}", name, id)
    local region = self.services[name] and self.services[name][info.region]
    if region then
        region:remove_by_index(info.id)
    end
end

function LoginMgr:on_service_ready(id, name, info)
    log_debug("[LoginMgr][on_service_ready] node: {}-{}, info: {}", name, id, info)
    local services = self.services[name]
    if not services then
        self.services[name] = {}
        services = self.services[name]
    end
    local region = services[info.region]
    if not region then
        region = Deque("id")
        services[info.region] = region
    end
    region:push_back(info)
end

--区服是否有可用节点
function LoginMgr:has_server(serv_name, region)
    local services = self.services[serv_name]
    if not services then
        return false
    end
    local sregion = services[region]
    return sregion ~= nil and not sregion:empty()
end

function LoginMgr:find_server(serv_name, region)
    local sregion = self.services[serv_name] and self.services[serv_name][region]
    if not sregion or sregion:empty() then
        return
    end
    local regions = sregion:get_indexs()
    local id, info = trandom(regions)
    return id, info.host, info.port
end

--心跳协议
function LoginMgr:on_heartbeat_req(message, body, response, session)
    response.time = quanta.now_ms
    response.serial = body.serial + 1
end

--客户端连上
function LoginMgr:on_socket_accept(session)
    log_debug("[LoginMgr][on_socket_accept] {} connected!", session.token)
end

--客户端连接断开
function LoginMgr:on_socket_error(session, token, err)
    local account = session.account
    if account then
        log_debug("[LoginMgr][on_socket_error] (t:{}-o:{}-u:{}) lost, because: {}!", token, account.open_id, account.user_id, err)
    end
end

function LoginMgr:pull_regions()
    local ok, status, body = http_client:call_get(self.admin_url, nil, { ["Accept"] = "application/json" })
    if not ok or not status or status >= 300 then
        log_warn("[LoginMgr][pull_regions] call admin failed: {}-{}", status, body)
        return
    end
    self.regions = {}
    self.regions_index = {}
    for _, conf in pairs(body) do
        tinsert(self.regions, conf)
        self.regions_index[conf.region] = true
    end
end

quanta.login_mgr = LoginMgr()

return LoginMgr
