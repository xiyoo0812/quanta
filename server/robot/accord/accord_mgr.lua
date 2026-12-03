-- accord_mgr.lua
import("robot/robot_mgr.lua")

local fdir          = stdfs.dir
local fstem         = stdfs.stem
local fremove       = stdfs.remove
local ssub          = string.sub
local supper        = string.upper
local ssplit        = string.split
local sformat       = string.format
local tunpack       = table.unpack
local log_debug     = logger.debug
local penum         = protobuf.enum
local pfields       = protobuf.fields
local make_dir      = quanta.make_dir
local read_file     = quanta.read_file
local write_file    = quanta.write_file

local ROBOT_CASE_DIR = "./data/cases/"

local scheduler     = quanta.get("scheduler")
local event_mgr     = quanta.get("event_mgr")

local HttpServer    = import("network/http_server.lua")

-- 用例名只做文件名，禁止路径分隔符与上跳，避免写到目录外
local function safe_name(name)
    if type(name) ~= "string" then return nil end
    name = name:match("^%s*(.-)%s*$") or ""
    if name == "" or name == "." then return nil end
    if name:find("[/\\]") or name:find("%.%.") then return nil end
    return name
end

local AccordMgr = singleton()
local prop = property(AccordMgr)
prop:reader("http_server", nil)
prop:reader("protos", {})
prop:reader("workers", {})
prop:reader("robot_cases", {})

function AccordMgr:__init()
    -- 创建HTTP服务器
    local server = HttpServer()
    server:listen(environ.addr("QUANTA_ACCORD_HTTP"))
    -- robot 编辑器接口
    server:register_get("/robot", "on_robot_page", self)
    server:register_get("/robot/logs", "on_robot_logs", self)
    server:register_get("/robot/case", "on_robot_case", self)
    server:register_get("/robot/cases", "on_robot_cases", self)
    server:register_get("/robot/protos", "on_robot_protos", self)
    server:register_get("/robot/status", "on_robot_status", self)
    server:register_get("/robot/message", "on_robot_message", self)
    server:register_post("/robot/run", "run_robot_case", self)
    server:register_post("/robot/node", "do_robot_node", self)
    server:register_post("/robot/stop", "do_robot_stop", self)
    server:register_post("/robot/case", "do_robot_case", self)
    server:register_del("/robot/case", "del_robot_case", self)
    service.modify_host(server:get_port())
    self.http_server = server
    -- 加载协议和用例
    self:load_protos()
    self:load_robot_cases()
end

-- 初始化协议数据
function AccordMgr:load_protos()
    local messages = protobuf.messages()
    for full_name, proto_name in pairs(messages) do
        local package_name = tunpack(ssplit(full_name, "."))
        local enum_type = package_name .. ".NCmdId"
        local msg_name = "NID_" .. supper(proto_name)
        local msg_id = penum(enum_type, msg_name)
        if msg_id then
            local values = {}
            local fields = pfields(full_name)
            for name, type in pairs(fields) do
                values[name] = type
            end
            self.protos[msg_name] = {
                msg_id = msg_id,
                name = msg_name,
                fields = values,
                type = ssub(proto_name, -3)
            }
        end
    end
end

function AccordMgr:load_robot_cases()
    make_dir(ROBOT_CASE_DIR)
    local cur_dirs = fdir(ROBOT_CASE_DIR)
    for _, file in pairs(cur_dirs) do
        if file.type == "regular" then
            local content = read_file(file.name)
            if content then
                self.robot_cases[fstem(file.name)] = content
            end
        end
    end
end

function AccordMgr:load_worker(open_id, create)
    local thread_name = self.workers[open_id]
    if thread_name then
        return thread_name
    end
    if create then
        thread_name = sformat("robot_worker_%s", open_id)
        scheduler:startup(thread_name, "robot.worker.robot")
        self.workers[open_id] = thread_name
        -- 同步用例到worker
        for name, case in pairs(self.robot_cases) do
            scheduler:call(thread_name, "update_case", case)
        end
        return thread_name
    end
end

-- http 回调
----------------------------------------------------------------------
---首页
function AccordMgr:on_robot_page(url, body, params)
    local html = "<html><head><meta charset=\"utf-8\"><title>Quanta Accord</title></head><body>"
    local hfile = read_file("../tools/robot/editor.html")
    if hfile then
        html = hfile
    end
    return html
end

---用例名称列表（正文由前端按需 GET /robot/case?name= 拉取）
function AccordMgr:on_robot_cases(url, body, params)
    local names = {}
    for name in pairs(self.robot_cases) do
        names[#names + 1] = name
    end
    table.sort(names)
    return { code = 0, msg = names }
end

---获取单个用例（与 goap 的 /goap/case 对齐）
function AccordMgr:on_robot_case(url, body, params)
    local name = safe_name(params.name)
    if not name then
        return { code = -1, msg = "invalid case name" }
    end
    local content = self.robot_cases[name] or read_file(sformat("%s%s.json", ROBOT_CASE_DIR, name))
    if not content then
        return { code = -1, msg = "case not found: " .. name }
    end
    return { code = 0, msg = content }
end

--获取所有协议
function AccordMgr:on_robot_protos(url, body, params)
    return { code = 0, msg = self.protos }
end

-- 拉取日志
function AccordMgr:on_robot_message(url, body, params)
    local open_id = params.open_id
    local thread_name = self:load_worker(open_id)
    if thread_name then
        local ok, messages = scheduler:call(thread_name, "fetch_robot_messages", open_id)
        if ok then
            return { code = 0, msg = messages }
        end
        return { code = -1, msg = "fetch robot messages failed" }
    end
    return { code = -1, msg = "robot worker not exist" }
end

-- 拉取日志
function AccordMgr:on_robot_logs(url, body, params)
    local open_id = params.open_id
    local thread_name = self:load_worker(open_id)
    if thread_name then
        local ok, logs = scheduler:call(thread_name, "fetch_robot_logs", open_id)
        if ok then
            return { code = 0, msg = logs }
        end
        return { code = -1, msg = "fetch robot logs failed" }
    end
    return { code = -1, msg = "robot worker not exist" }
end

-- 拉取状态
function AccordMgr:on_robot_status(url, body, params)
    local open_id = params.open_id
    local thread_name = self:load_worker(open_id, false)
    if thread_name then
        local ok, status = scheduler:call(thread_name, "fetch_robot_states", open_id)
        if ok then
            return { code = 0, msg = status }
        end
        return { code = -1, msg = "fetch robot status failed" }
    end
    return { code = -1, msg = "robot worker not exist" }
end

-- 执行节点
function AccordMgr:do_robot_node(url, body, params)
    log_debug("[AccordMgr][do_robot_node] params:{}, data:{}", params, body)
    local open_id = params.open_id
    local thread_name = self:load_worker(open_id, false)
    if thread_name then
        local ok, res = scheduler:call(thread_name, "run_robot_node", open_id, body)
        if ok then
            return { code = res and 0 or -1, msg = res and "success" or "failed" }
        end
        return { code = -1, msg = res }
    end
    return { code = -1, msg = "robot worker not exist" }
end

-- 执行用例
function AccordMgr:run_robot_case(url, body, params)
    log_debug("[AccordMgr][run_robot_case] params:{}, data:{}", params, body)
    local open_id = params.open_id
    local thread_name = self:load_worker(open_id, true)
    if thread_name then
        local debug = params.debug == "1"
        local interval = tonumber(params.interval) or 1000
        local case = { name = body.name, root = body.root, nodes = body.nodes }
        local ok, res = scheduler:call(thread_name, "run_robot_case", open_id, body.params, case, interval, debug)
        if ok then
            return { code = res and 0 or -1, msg = res and "success" or "failed" }
        end
        return { code = -1, msg = res }
    end
    return { code = -1, msg = "robot worker not exist" }
end

-- 停止用例
function AccordMgr:do_robot_stop(url, body, params)
    log_debug("[AccordMgr][do_robot_stop] body:{}", body)
    local open_id = params.open_id
    local thread_name = self:load_worker(open_id, false)
    if thread_name then
        scheduler:call(thread_name, "stop_robot_case", open_id)
        event_mgr:fire_frame(function()
            scheduler:shutdown(thread_name)
            self.workers[open_id] = nil
        end)
    end
    return { code = -1, msg = "success" }
end

-- 保存用例
function AccordMgr:do_robot_case(url, body, params)
    log_debug("[AccordMgr][do_robot_case] params:{}", params)
    local name = safe_name(params.name)
    if not name then
        return { code = -1, msg = "invalid case name" }
    end
    local path = sformat("%s%s.json", ROBOT_CASE_DIR, name)
    if not write_file(path, body) then
        return { code = -1, msg = "write case file failed" }
    end
    scheduler:broadcast("update_case", body)
    self.robot_cases[name] = body
    return { code = 0, msg = "success" }
end

-- 删除用例
function AccordMgr:del_robot_case(url, body, params)
    log_debug("[AccordMgr][del_robot_case] params:{}", params)
    local name = safe_name(params.name)
    if not name then
        return { code = -1, msg = "invalid case name" }
    end
    self.robot_cases[name] = nil
    scheduler:broadcast("delete_case", name)
    fremove(ROBOT_CASE_DIR .. name .. ".json")
    return { code = 0, msg = "success" }
end

quanta.accord_mgr = AccordMgr()

return AccordMgr
