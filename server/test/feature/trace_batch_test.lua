--trace_batch_test.lua
--链路异步批量导出 + span/chain 池复用用例（JSON/zipkin 模式）

local log_info      = logger.info
local sformat       = string.format

local thread_mgr    = quanta.get("thread_mgr")

local TestCase      = import("test/case.lua")
local TraceBatchTest = class(TestCase)

local HTTP_PORT     = 19103

local function find_span(spans, name)
    for _, span in ipairs(spans) do
        if type(span) == "table" and span.name == name then
            return span
        end
    end
end

--在所有收到的批次里找包含指定 span 的批次
local function find_batch(batches, name)
    for _, batch in ipairs(batches) do
        if type(batch) == "table" and find_span(batch, name) then
            return batch
        end
    end
end

function TraceBatchTest:run()
    local TraceExporter = import("feature/trace_exporter.lua")
    local Span = import("feature/span.lua")
    local Chain = import("feature/chain.lua")
    local HttpServer = import("network/http_server.lua")

    --本地接收端：替代 Alloy 的 zipkin JSON 入口
    local received = {}
    local server = HttpServer()
    server:listen("127.0.0.1", HTTP_PORT)
    server:register_post("/traces", function(url, body, params, headers)
        received[#received + 1] = body
        return { code = 0 }
    end)
    thread_mgr:sleep(100)

    --切换到本地接收端（避免发往环境变量里的默认地址）
    TraceExporter:configure(nil, sformat("http://127.0.0.1:%d/traces", HTTP_PORT))
    self:check_true("exporter configured", TraceExporter:get_has_url() == true, TraceExporter:get_js_url())

    ------------------------------------------------------------------
    --1. 嵌套 span 树：关闭后入队，flush 后同一批发送，父子关系/traceId 正确
    ------------------------------------------------------------------
    local trace_hex, root_id, child_id
    local function trace_child()
        local child<close> = quanta.traceing("batch_child")
        child:add_tag("layer", 2)
        child:add_annotation("child_enter")
        child_id = child.id
    end
    local function trace_root()
        local root<close> = quanta.traceing("batch_root")
        root:add_tag("layer", 1)
        root:add_annotation("root_enter")
        trace_hex = quanta.trace_id()
        root_id = root.id
        trace_child()
    end
    trace_root()

    self:check_true("span tree created", trace_hex ~= nil and root_id ~= nil and child_id ~= nil,
        { trace_hex, root_id, child_id })
    self:check_equal("trace reset after root", quanta.trace_id(), "")

    local flushed = TraceExporter:flush()
    self:check_true("flush returns true", flushed == true, flushed)
    self:check_true("receiver got batch", #received > 0, #received)

    local batch = find_batch(received, "batch_root")
    self:check_true("batch found", batch ~= nil, #received)
    local root_span = batch and find_span(batch, "batch_root")
    local child_span = batch and find_span(batch, "batch_child")
    self:check_true("batch contains both spans", root_span ~= nil and child_span ~= nil, #received)
    if root_span and child_span then
        self:check_equal("root traceId matched", root_span.traceId, trace_hex)
        self:check_equal("child traceId matched", child_span.traceId, trace_hex)
        self:check_true("root has no parent", root_span.parent_id == nil, root_span.parent_id)
        self:check_equal("child parent is root id", child_span.parent_id, root_span.id)
        self:check_true("span ids are hex strings", type(root_span.id) == "string" and type(child_span.id) == "string",
            { root_span.id, child_span.id })
        self:check_equal("root tag", root_span.tags and root_span.tags.layer, "1")
        self:check_equal("child tag", child_span.tags and child_span.tags.layer, "2")
        self:check_true("root annotation", type(root_span.annotations) == "table"
            and root_span.annotations[1] and root_span.annotations[1].value == "root_enter", root_span.annotations)
        self:check_true("duration number", type(root_span.duration) == "number" and root_span.duration >= 0,
            root_span.duration)
        self:check_true("timestamp number", type(root_span.timestamp) == "number" and root_span.timestamp > 0,
            root_span.timestamp)
        self:check_true("local endpoint", type(root_span.localEndpoint) == "table"
            and type(root_span.localEndpoint.serviceName) == "string", root_span.localEndpoint)
    end

    ------------------------------------------------------------------
    --2. 池复用：span / chain 对象回收后再取应为同一对象且字段已重置
    ------------------------------------------------------------------
    local chain1 = Chain.acquire(0)
    self:check_true("chain acquire has id", type(chain1.id) == "number" and chain1.id > 0, chain1.id)
    local span_x = Span.acquire("reuse_x", chain1)
    span_x:add_tag("probe", 1)
    Span.release(span_x)
    local span_y = Span.acquire("reuse_y", chain1)
    self:check_true("span object reused", span_x == span_y, { tostring(span_x), tostring(span_y) })
    self:check_equal("reused span name reset", span_y.name, "reuse_y")
    self:check_true("reused span tags cleaned", next(span_y.tags) == nil, next(span_y.tags))
    Span.release(span_y)

    chain1:release()
    local chain2 = Chain.acquire(0)
    self:check_true("chain object reused", chain2 == chain1, { tostring(chain1), tostring(chain2) })
    self:check_true("reused chain span_id reset", chain2.span_id == 0, chain2.span_id)
    chain2:release()

    ------------------------------------------------------------------
    --3. 恢复环境默认配置并关闭本地接收端
    ------------------------------------------------------------------
    TraceExporter:configure()
    self:check_true("exporter restored", TraceExporter:get_has_url() == true, TraceExporter:get_js_url())
    server:on_quit()

    log_info("[trace_batch] done: batch/parent/reuse ok")
end

return TraceBatchTest
