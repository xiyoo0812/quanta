--center_mgr.lua

import("basic/cmdline.lua")

local json              = require("ljson")
local MetricSD          = import("center/metric_sd.lua")
local HttpServer        = import("network/http_server.lua")

local log_err           = logger.err
local log_warn          = logger.warn
local log_debug         = logger.debug
local sformat           = string.format
local tunpack           = table.unpack
local read_file         = quanta.read_file

local cmdline           = quanta.get("cmdline")
local event_mgr         = quanta.get("event_mgr")
local timer_mgr         = quanta.get("timer_mgr")
local registry_mgr      = quanta.get("registry_mgr")

local INCR              = quanta.enum("PortMode", "INCR")
local LOCAL             = quanta.enum("GMType", "LOCAL")
local SUCCESS           = quanta.enum("KernCode", "SUCCESS")
local SECOND_10_MS      = quanta.enum("PeriodTime", "SECOND_10_MS")

local signal_quit       = signal.quit

local CenterMgr = singleton()
local prop = property(CenterMgr)
prop:reader("gm_addr", "")
prop:reader("handlers", {})
prop:reader("services", {})
prop:reader("gm_status", false)
prop:reader("http_server", nil)

function CenterMgr:__init()
    --监听事件
    event_mgr:listen_event(self, "rpc_register_command")
    event_mgr:listen_event(self, "rpc_execute_command")
    event_mgr:listen_event(self, "rpc_execute_packet")
    --端口解析
    local ip, port = environ.addr("QUANTA_GM_HTTP")
    --创建HTTP服务器
    local httpsvr = HttpServer()
    httpsvr:listen(ip, port, INCR)
    self.gm_addr = sformat("http://%s:%s", httpsvr:get_ip(), httpsvr:get_port())
    self.http_server = httpsvr
    --注册GM Handler
    self:register_handler(LOCAL, self, "exec_local_cmd")
    --运维接口(原discover提供)
    self:enable_ops()
    --是否开启GM功能
    if environ.status("QUANTA_GM_SERVER") then
        self.gm_status = true
        self:enable_webgm()
    end
end

function CenterMgr:register_post(url, handler, target)
    self.http_server:register_post(url, handler, target)
end

function CenterMgr:register_get(url, handler, target)
    self.http_server:register_get(url, handler, target)
end

function CenterMgr:unregister_url(url)
    self.http_server:unregister(url)
end

--获取运维HTTP监听地址（ip:port）
function CenterMgr:get_gm_addr()
    local ip, port = self.http_server:get_ip(), self.http_server:get_port()
    return ip, port
end

--获取指标抓取端点（中心化采集：全部指标由center汇总，仅暴露center自身）
function CenterMgr:get_metric_target()
    local metric_mgr = quanta.metric_mgr
    if metric_mgr then
        return metric_mgr:get_advertise()
    end
    return nil
end

----------------------------------------------------------------------
--运维接口(原discover的HTTP服务)
----------------------------------------------------------------------
function CenterMgr:enable_ops()
    self:register_post("/ops/command", "on_server_command", self)
    self:register_post("/ops/shutdown", "on_server_shutdown", self)
    self:register_get("/metrics/targets", "on_metrics_targets", self)
end

function CenterMgr:disable_ops()
    self:unregister_url("/ops/command")
    self:unregister_url("/ops/shutdown")
    self:unregister_url("/metrics/targets")
end

--GET /metrics/targets：Prometheus HTTP SD 数据（仅供内网）
--中心化采集：各节点指标上报给center汇总，此处仅暴露center自身端点，Alloy discovery.http 自动发现
function CenterMgr:on_metrics_targets(url, body, params, headers)
    local labels = { service = quanta.service_name, cluster = tostring(quanta.cluster), region = tostring(quanta.region) }
    local list = MetricSD.build(self:get_metric_target(), labels)
    return json.encode(list, false, true), { ["Content-Type"] = "application/json" }
end

--向指定节点转发rpc, 或向某服务广播
--body: {token=节点token, rpc=协议名, data=参数} 或 {service_name=服务名, rpc=协议名, data=参数}
function CenterMgr:on_server_command(url, body)
    log_debug("[CenterMgr][on_server_command]: {}", body)
    local function handler_cmd(jbody)
        if jbody.token then
            local ok, res = registry_mgr:call_node(jbody.token, jbody.rpc, jbody.data)
            if not ok then
                return { code = 1, msg = "call node failed!" }
            end
            return res
        end
        registry_mgr:broadcast_service(jbody.service_name, jbody.rpc, jbody.data)
        return { code = 0, msg = "broadcast all nodes server!" }
    end
    local ok, res = pcall(handler_cmd, body)
    if not ok then
        log_warn("[CenterMgr][on_server_command] pcall: {}", res)
        return { code = 1, msg = res }
    end
    return res
end

--全集群停机: 向所有已注册节点下发停机指令, 然后自身退出
function CenterMgr:on_server_shutdown(url, body)
    log_debug("[CenterMgr][on_server_shutdown] center quit")
    registry_mgr.rpc_server:broadcast("rpc_server_shutdown", body.data)
    --关闭会话连接
    timer_mgr:loop(SECOND_10_MS, function()
        log_warn("[CenterMgr][on_server_shutdown]->service:{}", quanta.name)
        signal_quit()
    end)
    return "success"
end

----------------------------------------------------------------------
--GM管理
----------------------------------------------------------------------
function CenterMgr:enable_webgm()
    self:register_get("/", "on_gm_page", self)
    self:register_get("/gmlist", "on_gmlist", self)
    self:register_post("/packet", "on_packet", self)
    self:register_post("/message", "on_packet", self)
    self:register_post("/command", "on_command", self)
end

function CenterMgr:disable_webgm()
    self:unregister_url("/")
    self:unregister_url("/gmlist")
    self:unregister_url("/packet")
    self:unregister_url("/command")
    self:unregister_url("/message")
end

--切换gm状态
function CenterMgr:gm_switch(status)
    self.gm_status = status
    if self.gm_status then
        self:enable_webgm()
    else
        self:disable_webgm()
    end
    return status
end

--rpc请求
---------------------------------------------------------------------
--注册GM
function CenterMgr:rpc_register_command(session, command_list, service_id)
    --同服务只执行一次
    if service_id and self.services[service_id] then
        return SUCCESS
    end
    for _, cmd in pairs(command_list) do
        cmdline:register_command(cmd.name, cmd.args, cmd.desc, cmd.gm_type, cmd.group, cmd.tip, cmd.example, service_id)
    end
    if service_id then
        self.services[service_id] = true
    end
    return SUCCESS
end

--执行gm, command：string
function CenterMgr:rpc_execute_command(session, command)
    log_debug("[CenterMgr][rpc_execute_command] command: {}", command)
    local res = self:exec_command(command)
    return SUCCESS, res
end

--执行gm, packet: table
function CenterMgr:rpc_execute_packet(session, packet)
    log_debug("[CenterMgr][rpc_execute_packet] packet: {}", packet)
    local res = self:exec_packet(packet)
    return SUCCESS, res
end

--http 回调
----------------------------------------------------------------------
--gm_page
function CenterMgr:on_gm_page(url, body, params)
    local page = read_file("../console/console.html")
    return page, {["Access-Control-Allow-Origin"] = "*", ["X-Frame-Options"]= "ALLOW_FROM"}
end

--gm列表
function CenterMgr:on_gmlist(url, body, params)
    return { text = "GM指令", nodes = cmdline:get_displays() }
end

--后台GM调用，字符串格式
function CenterMgr:on_command(url, body)
    log_debug("[CenterMgr][on_command] body: {}", body)
    return self:exec_command(body.data)
end

--后台GM调用，table格式
function CenterMgr:on_packet(url, body)
    log_debug("[CenterMgr][on_packet] body: {}", body)
    return self:exec_packet(body.data)
end

-------------------------------------------------------------------------
--后台GM执行，字符串格式
function CenterMgr:exec_command(command)
    local fmtargs, err = cmdline:parser_command(command)
    if not fmtargs then
        return { code = 1, msg = err }
    end
    return self:dispatch_pre_command(fmtargs)
end

--后台GM执行，table格式
--packet必须有name字段，作为cmd_name
function CenterMgr:exec_packet(packet)
    local fmtargs, err = cmdline:parser_data(packet)
    if not fmtargs then
        return { code = 1, msg = err }
    end
    return self:dispatch_pre_command(fmtargs)
end

--参数分发预处理
function CenterMgr:dispatch_pre_command(fmtargs)
    local status_ok, args = event_mgr:notify_event("on_center_command", fmtargs.name, fmtargs.args)
    --无额外处理
    if not status_ok then
        return self:dispatch_command(fmtargs.args, fmtargs.type, fmtargs.service)
    end
    return self:dispatch_command(args, fmtargs.type, fmtargs.service)
end

--分发command
function CenterMgr:dispatch_command(cmd_args, gm_type, service_id)
    local handler = self.handlers[gm_type]
    if not handler then
        return { code = 1, msg = "gm_type error" }
    end
    local target, func_name = tunpack(handler)
    return target[func_name](target, service_id, tunpack(cmd_args))
end

--注册handler
function CenterMgr:register_handler(gm_type, target, func_name)
    local callback_func = target[func_name]
    if not callback_func or type(callback_func) ~= "function" then
        log_err("[CenterMgr][register_handler] gm_type({}) handler not define!", gm_type)
        return
    end
    self.handlers[gm_type] = { target, func_name }
end

--local command
function CenterMgr:exec_local_cmd(service_id, cmd_name, ...)
    local ok, res = event_mgr:notify_event(cmd_name, ...)
    if not ok then
        return { code = 1, msg = res }
    end
    return { code = 0, msg = res }
end

quanta.center_mgr = CenterMgr()

return CenterMgr
