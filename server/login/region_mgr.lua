--region_mgr.lua
--区服列表与状态管理: 启动从配置表加载, 运行期每分钟从管理后台拉取更新
local json         = require("ljson")

local tsort        = table.sort
local tsize        = table.size
local jdecode      = json.decode
local log_info     = logger.info
local log_warn     = logger.warn
local log_err      = logger.err

local config_mgr   = quanta.get("config_mgr")
local update_mgr   = quanta.get("update_mgr")
local thread_mgr   = quanta.get("thread_mgr")
local protobuf_mgr = quanta.get("protobuf_mgr")
local http_client  = quanta.http_client()

local STATUS_NORMAL = 0
local STATUS_FULL   = 2
local SVR_STATUS_UPHOLD = protobuf_mgr:enum("server_status", "SERVER_STATUS_UPHOLD")

local RegionMgr = singleton()
local prop = property(RegionMgr)
prop:reader("global", true)         -- 是否全球同服(QUANTA_GLOBAL)
prop:reader("regions", {})          -- 区服列表
prop:reader("admin_url", nil)       -- 管理后台区服列表地址

function RegionMgr:__init()
    --QUANTA_GLOBAL=1全球同服, 0分区分服; 未配置时默认全球同服
    self.global = environ.number("QUANTA_GLOBAL", 1) > 0
    self.admin_url = environ.get("QUANTA_ADMIN_URL")
    update_mgr:attach_minute(self)
    self:load_config()
end

--默认区服: 全球同服时固定使用登录进程REGION
function RegionMgr:default_region()
    return quanta.region or 1
end

--启动配置: 区服列表来自region.xlsm导出
function RegionMgr:load_config()
    local regions = {}
    local conf_tab = config_mgr:init_table("region", "id")
    for _, conf in conf_tab:iterator() do
        if conf.enable then
            local region = conf.id
            regions[region] = {
                region = region,
                name = conf.name or tostring(region),
                status = conf.status or STATUS_NORMAL
            }
        end
    end
    self.regions = regions
    log_info("[RegionMgr][load_config] global({}) regions({})", self.global, tsize(regions))
end

--区服是否存在且可用配置
function RegionMgr:is_valid(region)
    if not region or region <= 0 then
        return false
    end
    if self.global then
        return region == self:default_region()
    end
    return self.regions[region] ~= nil
end

function RegionMgr:get_info(region)
    return self.regions[region]
end

function RegionMgr:get_status(region)
    local info = self.regions[region]
    return info and info.status or STATUS_NORMAL
end

--解析区服: 请求/账号记录 > 默认区服; check_service表示同时需要gateway与lobby节点
function RegionMgr:resolve_region(region, account, check_service)
    local default_region = self:default_region()
    region = region or 0
    if region <= 0 and account then
        region = account.region or 0
    end
    if region <= 0 then
        region = default_region
    end
    local valid = self:is_valid(region)
    if valid and check_service then
        local login_mgr = quanta.get("login_mgr")
        valid = login_mgr:has_server("gateway", region) and login_mgr:has_server("lobby", region)
    end
    if not valid then
        log_err("[RegionMgr][resolve_region] region({}) invalid!", region)
        return
    end
    return region
end

--下发所有区服信息(角色列表在账号信息中统一下发)
function RegionMgr:pack_servers(response)
    local login_mgr = quanta.get("login_mgr")
    local servers = {}
    for _, info in ipairs(self:list()) do
        local status = info.status
        if not login_mgr:has_server("gateway", info.region) or not login_mgr:has_server("lobby", info.region) then
            status = SVR_STATUS_UPHOLD
        end
        servers[#servers + 1] = { region = info.region, name = info.name, status = status }
    end
    response.servers = servers
end

--每分钟从管理后台拉取区服列表与状态(HTTP会yield, 需放到协程中)
function RegionMgr:on_minute()
    thread_mgr:fork(self.pull_regions, nil, self)
end

function RegionMgr:pull_regions()
    if not self.admin_url or #self.admin_url == 0 then
        return
    end
    local ok, status, body = http_client:call_get(self.admin_url, nil, { ["Accept"] = "application/json" })
    if not ok or not status or status >= 300 then
        log_warn("[RegionMgr][pull_regions] call admin failed: {}-{}", status, body)
        return
    end
    local data = body
    if type(data) == "string" then
        local decode_ok, result = pcall(jdecode, data)
        if not decode_ok or type(result) ~= "table" then
            log_warn("[RegionMgr][pull_regions] decode failed: {}", data)
            return
        end
        data = result
    end
    if type(data) ~= "table" then
        log_warn("[RegionMgr][pull_regions] invalid response!")
        return
    end
    --支持 {code=0, servers={...}}、{data={servers={...}}} 或直接返回数组
    local servers = data.servers or data.regions or (type(data.data) == "table" and (data.data.servers or data.data.regions))
    if not servers and type(data[1]) == "table" then
        servers = data
    end
    if type(servers) ~= "table" then
        log_warn("[RegionMgr][pull_regions] servers not found!")
        return
    end
    local regions = {}
    for _, item in pairs(servers) do
        local region = tonumber(item.id or item.region)
        local status_id = tonumber(item.status) or STATUS_NORMAL
        if region and region > 0 and (item.enable == nil or item.enable) and status_id >= STATUS_NORMAL and status_id <= STATUS_FULL then
            regions[region] = {
                region = region,
                name = item.name or tostring(region),
                status = status_id
            }
        end
    end
    if not next(regions) then
        log_warn("[RegionMgr][pull_regions] servers empty, keep last regions!")
        return
    end
    self.regions = regions
    log_info("[RegionMgr][pull_regions] update regions({})", tsize(regions))
end

--拉取区服列表: 全球同服时返回登录进程所在区服
function RegionMgr:list()
    if self.global then
        local region = self:default_region()
        local info = self.regions[region]
        return { { region = region, name = info and info.name or tostring(region),
            status = info and info.status or STATUS_NORMAL } }
    end
    local regions = {}
    for _, info in pairs(self.regions) do
        regions[#regions + 1] = { region = info.region, name = info.name, status = info.status }
    end
    tsort(regions, function(l, r) return l.region < r.region end)
    return regions
end

quanta.region_mgr = RegionMgr()

return RegionMgr
