-- accord_mgr.lua
import("robot/robot_mgr.lua")
import("goap/goap.lua")

local iopen         = io.open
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

local field_type = {
    [1] =  "double",
    [2] =  "float",
    [3] =  "int64/sint64",
    [4] =  "uint64",
    [5] =  "int32/sint32",
    [6] =  "fixed64",
    [7] =  "fixed32",
    [8] =  "bool",
    [9] =  "string",
    [10] =  "group",
    [11] =  "message",
    [12] =  "bytes",
    [13] =  "uint32",
    [14] =  "enum",
    [15] =  "sfixed32",
    [16] =  "sfixed64",
    [17] =  "sint32",
    [18] =  "sint64"
}

local scheduler     = quanta.get("scheduler")
local event_mgr     = quanta.get("event_mgr")

local HttpServer    = import("network/http_server.lua")
local goap_mgr      = import("goap/goap.lua")

-- 用例存档目录（工作目录为 bin/）
local ROBOT_CASE_DIR = "./data/cases/"
local GOAP_CASE_DIR  = "./data/goaps/"

-- 逐级创建目录（stdfs.mkdir 不递归），已存在直接返回
local function ensure_dir(path)
    if stdfs.dir(path) then return true end
    stdfs.mkdir("./data/")
    stdfs.mkdir(path)
    return stdfs.dir(path) ~= nil
end

-- 用例名只做文件名，禁止路径分隔符与上跳，避免写到目录外
local function safe_name(name)
    if type(name) ~= "string" then return nil end
    name = name:match("^%s*(.-)%s*$") or ""
    if name == "" or name == "." then return nil end
    if name:find("[/\\]") or name:find("%.%.") then return nil end
    return name
end

local function read_file(path)
    local file = iopen(path, "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
end

local AccordMgr = singleton()
local prop = property(AccordMgr)
prop:reader("http_server", nil)
prop:reader("protos", {})
prop:reader("workers", {})
prop:reader("goap_cases", {})
prop:reader("robot_cases", {})

function AccordMgr:__init()
    -- 创建HTTP服务器
    local server = HttpServer()
    server:listen(environ.addr("QUANTA_ACCORD_HTTP"))
    -- 允许 GOAP 编辑器以 file:// 打开时跨域访问求解接口
    server:enable_cors()
    -- 页面入口：两个编辑器各一个命名空间，只有 /robot 与 /goap
    server:register_get("/robot", "on_robot_page", self)
    -- robot 编辑器接口
    server:register_get("/robot/logs", "on_robot_logs", self)
    server:register_get("/robot/cases", "on_robot_cases", self)
    server:register_get("/robot/case", "on_robot_case", self)
    server:register_get("/robot/protos", "on_robot_protos", self)
    server:register_get("/robot/status", "on_robot_status", self)
    server:register_get("/robot/message", "on_robot_message", self)
    server:register_post("/robot/run", "run_robot_case", self)
    server:register_post("/robot/node", "do_robot_node", self)
    server:register_post("/robot/stop", "do_robot_stop", self)
    server:register_post("/robot/case", "do_robot_case", self)
    server:register_del("/robot/case", "del_robot_case", self)
    -- GOAP 编辑器：页面、用例清单、单个工程读写、脚本注册表、加载与求解
    server:register_get("/goap", "on_goap_page", self)
    server:register_get("/goap/cases", "on_goap_cases", self)
    server:register_get("/goap/case", "on_goap_case", self)
    server:register_get("/goap/scripts", "on_goap_scripts", self)
    server:register_get("/goap/summary", "on_goap_summary", self)
    server:register_post("/goap/case", "do_goap_case", self)
    server:register_del("/goap/case", "del_goap_case", self)
    server:register_post("/goap/load", "do_goap_load", self)
    server:register_post("/goap/plan", "do_goap_plan", self)
    service.modify_host(server:get_port())
    self.http_server = server
    -- 加载协议和用例
    self:load_protos()
    self:load_goap_cases()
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
                values[name] = field_type[type]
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
    ensure_dir(ROBOT_CASE_DIR)
    local cur_dirs = stdfs.dir(ROBOT_CASE_DIR)
    if not cur_dirs then return end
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
    local hfile = iopen("../tools/robot/editor.html", "rb")
    if hfile then
        html = hfile:read("*a")
        hfile:close()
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
    local content = self.robot_cases[name]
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
    ensure_dir(ROBOT_CASE_DIR)
    local file = iopen(ROBOT_CASE_DIR .. name .. ".json", "wb")
    if not file then
        return { code = -1, msg = "open case file failed" }
    end
    scheduler:broadcast("update_case", body)
    self.robot_cases[name] = body
    file:write(body)
    file:close()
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

-- GOAP 编辑器接口
----------------------------------------------------------------------
-- 扫描 data/goaps，缓存全部工程原文（与 robot 用例一致：{ 名称 = json原文 }）
function AccordMgr:load_goap_cases()
    self.goap_cases = {}
    ensure_dir(GOAP_CASE_DIR)
    local cur_dirs = stdfs.dir(GOAP_CASE_DIR)
    if not cur_dirs then return end
    for _, file in pairs(cur_dirs) do
        if file.type == "regular" and file.name:sub(-5) == ".json" then
            local text = read_file(file.name)
            if text then
                self.goap_cases[fstem(file.name)] = text
            end
        end
    end
end

-- 编辑器页面（与 robot 编辑器同机部署）
function AccordMgr:on_goap_page(url, body, params)
    local html = read_file("../tools/goapeditor/editor.html")
    if not html then
        return "<html><head><meta charset=\"utf-8\"></head><body>goap editor not found</body></html>"
    end
    return html
end

-- 用例名称列表（正文由前端按需 GET /goap/case?name= 拉取）
function AccordMgr:on_goap_cases(url, body, params)
    local names = {}
    for name in pairs(self.goap_cases) do
        names[#names + 1] = name
    end
    table.sort(names)
    return { code = 0, msg = names }
end

-- 读取单个工程：从文件读原文（清单未命中时的兜底）
function AccordMgr:on_goap_case(url, body, params)
    local name = safe_name(params.name)
    if not name then
        return { code = -1, msg = "invalid case name" }
    end
    local text = self.goap_cases[name] or read_file(GOAP_CASE_DIR .. name .. ".json")
    if not text then
        return { code = -1, msg = "case not found: " .. name }
    end
    return { code = 0, msg = text }
end

-- 脚本钩子注册表 + 当前加载状态
function AccordMgr:on_goap_scripts(url, body, params)
    local summary = goap_mgr:summary()
    return {
        code = 0,
        msg = {
            scripts = summary.scripts,
            loaded = summary.loaded,
            diagnostics = summary.diagnostics,
        },
    }
end

function AccordMgr:on_goap_summary(url, body, params)
    return { code = 0, msg = goap_mgr:summary() }
end

-- 保存单个工程：body 为编辑器导出的 JSON 原文（text/plain），直接落盘
function AccordMgr:do_goap_case(url, body, params)
    local name = safe_name(params.name)
    if not name then
        return { code = -1, msg = "invalid case name" }
    end
    if type(body) ~= "string" or body == "" then
        return { code = -1, msg = "config body required (Content-Type: text/plain)" }
    end
    ensure_dir(GOAP_CASE_DIR)
    local file = iopen(GOAP_CASE_DIR .. name .. ".json", "wb")
    if not file then
        return { code = -1, msg = "open goap case file failed" }
    end
    file:write(body)
    file:close()
    self.goap_cases[name] = body
    log_debug("[AccordMgr][do_goap_case] saved:{} size:{}", name, #body)
    return { code = 0, msg = "success" }
end

function AccordMgr:del_goap_case(url, body, params)
    local name = safe_name(params.name)
    if not name then
        return { code = -1, msg = "invalid case name" }
    end
    self.goap_cases[name] = nil
    fremove(GOAP_CASE_DIR .. name .. ".json")
    return { code = 0, msg = "success" }
end

-- 只加载配置到管理器（不求解），返回配置摘要
function AccordMgr:do_goap_load(url, body, params)
    if type(body) ~= "table" then return { code = -1, msg = "invalid body" } end
    local ok, err = goap_mgr:load(body.config or body)
    if not ok then return { code = -1, msg = tostring(err) } end
    return { code = 0, msg = "success", data = goap_mgr:summary() }
end

-- 求解：body = { config, goal, opts }；每次按编辑器当前配置重新 load 后调用 run
function AccordMgr:do_goap_plan(url, body, params)
    if type(body) ~= "table" then return { code = -1, msg = "invalid body" } end
    local config = body.config
    local opts = body.opts or {}
    local goal = body.goal or opts.goal
    if not config then return { code = -1, msg = "config required" } end
    if not goal then return { code = -1, msg = "goal required" } end
    local ok, err = goap_mgr:load(config)
    if not ok then return { code = -1, msg = tostring(err) } end
    local pok, res = pcall(goap_mgr.run, goap_mgr, goal, opts)
    if not pok then return { code = -1, msg = "plan failed: " .. tostring(res) } end
    return {
        code = res.ok and 0 or -1,
        msg = res.ok and "success" or (res.error or "no plan found"),
        data = res,
    }
end

quanta.accord_mgr = AccordMgr()

return AccordMgr
