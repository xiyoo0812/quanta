--login_mgr.lua
local log_err       = logger.err
local log_warn      = logger.warn
local log_debug     = logger.debug
local trandom       = qtable.random
local tinsert       = table.insert

local login_dao     = quanta.get("login_dao")
local event_mgr     = quanta.get("event_mgr")
local config_mgr    = quanta.get("config_mgr")
local update_mgr    = quanta.get("update_mgr")
local protobuf_mgr  = quanta.get("protobuf_mgr")
local center_agent  = quanta.get("center_agent")

local http_client   = quanta.http_client()

local Deque         = import("container/deque.lua")

--区服状态
local REGION_UPHOLD = quanta.enum("RegionStatus", "UPHOLD")
--区服模式
local REGION_WHITE  = quanta.enum("RegionMode", "WHITE")
local REGION_CODE   = quanta.enum("RegionMode", "CODE")

local WHITE_LIMIT   = protobuf_mgr:error_code("LOGIN_WHITE_LIMIT")
local SERVER_UPHOLD = protobuf_mgr:error_code("LOGIN_SERVER_UPHOLD")
local REGION_INVALID= protobuf_mgr:error_code("LOGIN_REGION_INVALID")
local ACTCODE_ERR   = protobuf_mgr:error_code("LOGIN_ACTIVATE_CODE_ERR")

local LoginMgr = singleton()
local prop = property(LoginMgr)
prop:reader("regions", {})
prop:reader("services", {})
prop:reader("regions_index", {})
prop:reader("white_list", {})       --白名单 open_id -> true
prop:reader("black_list", {})       --黑名单 open_id -> true
prop:reader("used_codes", {})       --已使用激活码 code -> true
prop:reader("global", true)         --是否全球同服(QUANTA_GLOBAL)
prop:reader("admin_url", nil)       --管理后台区服列表地址
prop:reader("sync_list_time", 0)    --上次同步白名单/黑名单的time
prop:reader("sync_code_time", 0)    --上次同步激活码已使用状态的time

function LoginMgr:__init()
    self.sync_time = quanta.now
    -- 网络事件监听
    event_mgr:listen_event(self, "on_socket_error")
    event_mgr:listen_event(self, "on_socket_accept")
    -- cs协议监听
    protobuf_mgr:register(self, "NID_HEARTBEAT_REQ", "on_heartbeat_req")
    -- 读取环境变量
    self.global = environ.status("QUANTA_GLOBAL")
    if not self.global then
        -- 加载配置
        self:load_regions()
        -- 读取管理后台地址
        self.admin_url = environ.get("QUANTA_ADMIN_URL")
    end
    -- 注册每分钟事件(拉取区服列表与运维数据)
    update_mgr:attach_minute(self, "sync_restricts")
    -- 服务启动: 拉取白名单/黑名单/激活码(增量)
    event_mgr:listen_trigger(self, "on_service_startup")
end

--服务启动: 拉取白名单/黑名单/激活码(增量)
function LoginMgr:on_service_startup()
    self:sync_restricts()
end

--拉取白名单/黑名单/激活码(增量)
function LoginMgr:sync_restricts()
    self:sync_lists()
    self:sync_active_codes()
    if self.admin_url then
        self.pull_regions()
    end
end

function LoginMgr:add_region(conf)
    tinsert(self.regions, conf)
    self.regions_index[conf.region] = conf
end

function LoginMgr:load_regions()
    local conf_tab = config_mgr:init_table("region", "region")
    for _, conf in conf_tab:iterator() do
        self:add_region(conf)
    end
end

function LoginMgr:pack_servers(response)
    response.global = self.global
    if not self.global then
        response.servers = self.regions
    end
end

--校验区服是否允许进入, 返回(ok, 错误码)
function LoginMgr:verify_region(region, open_id, code)
    local conf = self.regions_index[region]
    if not conf then
        return false, REGION_INVALID
    end
    --维护中的区服直接拒绝
    if conf.status == REGION_UPHOLD then
        return false, SERVER_UPHOLD
    end
    --白名单模式校验open_id
    if conf.mode == REGION_WHITE and self.white_list[open_id] == nil then
        return false, WHITE_LIMIT
    end
    --激活码模式: 实时查库校验并写库核销
    if conf.mode == REGION_CODE then
        --已使用激活码(内存缓存)快速拒绝
        if self.used_codes[code] then
            return false, ACTCODE_ERR
        end
        --实时查库校验并写库核销(一次条件更新完成)
        local claimed, reason = login_dao:use_activate_code(code, open_id)
        if not claimed then
            log_err("[LoginMgr][verify_region] code:{} use failed: {}", code, reason)
            return false, ACTCODE_ERR
        end
        self.used_codes[code] = true
    end
    return true
end

function LoginMgr:in_black_list(open_id)
    return self.black_list[open_id] == true
end

--观察服务
function LoginMgr:watch_service(serv_name)
    center_agent:watch_service(self, serv_name)
end

function LoginMgr:on_service_close(id, name, info)
    log_debug("[LoginMgr][on_service_close] node: {}-{}", name, id)
    local services = self.services[name]
    if services then
        local region = services[info.region]
        if region then
            region:remove_by_index(info.id)
        end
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

function LoginMgr:find_server(serv_name, region)
    local services = self.services[serv_name]
    if not services then
        return
    end
    local sregion = services[region]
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

--增量拉取白名单/黑名单
function LoginMgr:sync_lists()
    local docs = login_dao:find_lists(self.sync_list_time)
    if docs then
         for _, doc in ipairs(docs or {}) do
            local openid = doc.openid
            self.black_list[openid] = doc.black and true or nil
            self.white_list[openid] = doc.white and true or nil
        end
        self.sync_list_time = quanta.now_ms
        log_debug("[LoginMgr][sync_lists] synced to time:{}", self.sync_list_time)
    end
end

--增量拉取激活码已使用状态
function LoginMgr:sync_active_codes()
    local docs = login_dao:find_activate_codes(self.sync_code_time)
    if docs then
        for _, doc in ipairs(docs or {}) do
            self.used_codes[doc.code] = doc.openid ~= ""
        end
        self.sync_code_time = quanta.now_ms
        log_debug("[LoginMgr][sync_active_codes] synced to time:{}", self.sync_code_time)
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
        self:add_region(conf)
    end
end

quanta.login_mgr = LoginMgr()

return LoginMgr
