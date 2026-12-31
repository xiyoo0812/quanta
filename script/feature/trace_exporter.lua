--trace_exporter.lua
--链路（zipkin）异步批量导出
--Span 关闭后固化数据并入队；达到批量阈值或每秒定时由独立导出协程编码+发送，不阻塞业务网络等待
--批量编码完成后 span 对象归还 Span 池，避免每 span 的对象/表分配

local sformat       = string.format
local tclean        = table.clean
local json          = require("ljson")
local guid_tobin    = luakit.guid_tobin
local guid_tohex    = luakit.guid_tohex
local pb_encode     = protobuf.encode
local log_err       = logger.err
local log_debug     = logger.debug

local update_mgr    = quanta.get("update_mgr")
local thread_mgr    = quanta.get("thread_mgr")

local Span          = import("feature/span.lua")

local http_client   = quanta.http_client()

local HOST_IP       = luabus.host()
local SERVICE_NAME  = sformat("%s<%s>[%s.%s]", quanta.name, quanta.pid, quanta.thread, quanta.tid)
local KIND_CLI      = protobuf.enum("zipkin.Kind", "CLIENT")
local ENDPOINT_JS   = { serviceName = SERVICE_NAME, ipv4 = HOST_IP }
local ENDPOINT_PB   = { service_name = SERVICE_NAME, ipv4 = HOST_IP }

local DEFAULT_BATCH_SPANS = 512       --单批 span 数阈值
local MAX_PENDING_SPANS   = 16384     --待发送队列上限（超出丢弃）
local LOG_INTERVAL_S      = 60        --发送失败日志最小间隔(秒)

local TraceExporter = singleton()
local prop = property(TraceExporter)
prop:reader("pb_url", nil)            --zipkin pb 地址
prop:reader("js_url", nil)            --zipkin json 地址
prop:reader("has_url", false)         --是否启用导出
prop:reader("active", {})             --当前收集中的 span 列表
prop:reader("spare", {})              --双缓冲备用列表
prop:reader("ctxs", {})               --复用的 zipkin 上下文数组
prop:reader("req_buf", {})            --复用的 pb 请求表
prop:reader("batch_spans", DEFAULT_BATCH_SPANS)
prop:reader("flushing", false)        --导出协程是否在跑
prop:reader("err_time", nil)          --上次失败日志时间(秒)
prop:reader("dropped", 0)             --丢弃计数
prop:reader("timer_started", false)

function TraceExporter:__init()
    self:configure()
end

--配置导出端点（默认读取环境变量；参数传 nil 表示沿用环境变量）
--pb_url 优先；两者都为空时不做发送，span 直接回收
function TraceExporter:configure(pb_url, js_url, batch_spans)
    self.pb_url = pb_url or environ.get("QUANTA_CHAIN_PB_URL")
    self.js_url = js_url or environ.get("QUANTA_CHAIN_JS_URL")
    self.has_url = (self.pb_url or self.js_url) ~= nil
    if batch_spans then
        self.batch_spans = batch_spans
    end
    if self.has_url and not self.timer_started then
        self.timer_started = true
        update_mgr:attach_second(self)
    end
end

--span 关闭后入队
function TraceExporter:push(span)
    if not self.has_url then
        Span.release(span)
        return
    end
    local active = self.active
    if #active >= MAX_PENDING_SPANS then
        self.dropped = self.dropped + 1
        Span.release(span)
        return
    end
    active[#active + 1] = span
    if #active >= self.batch_spans then
        self:schedule_flush()
    end
end

--每秒兜底：积压的 span 定时刷出
function TraceExporter:on_second()
    if #self.active > 0 then
        self:schedule_flush()
    end
end

--调度导出协程（业务路径只做 fork）
function TraceExporter:schedule_flush()
    if self.flushing then
        return
    end
    self.flushing = true
    thread_mgr:fork(TraceExporter.flush_task, nil, self)
end

function TraceExporter:flush_task()
    self:flush()
    self.flushing = false
    --导出期间又积压到阈值则继续
    if #self.active >= self.batch_spans then
        self:schedule_flush()
    end
end

--填充 zipkin pb 上下文（复用 ctx 表）
local function fill_pb_ctx(ctx, span)
    ctx.kind = KIND_CLI
    ctx.tags = span.tags
    ctx.name = span.name
    ctx.trace_id = span.trace_bin
    ctx.timestamp = span.timestamp
    ctx.annotations = span.annotations
    ctx.duration = span.duration
    ctx.parent_id = span.full_parent_id and guid_tobin(span.full_parent_id) or nil
    ctx.id = guid_tobin(span.full_id)
    ctx.local_endpoint = ENDPOINT_PB
end

--填充 zipkin json 上下文（复用 ctx 表）
local function fill_js_ctx(ctx, span)
    ctx.kind = KIND_CLI
    ctx.tags = span.tags
    ctx.name = span.name
    ctx.traceId = span.trace_hex
    ctx.timestamp = span.timestamp
    ctx.annotations = span.annotations
    ctx.duration = span.duration
    ctx.parent_id = span.full_parent_id and guid_tohex(span.full_parent_id) or nil
    ctx.id = guid_tohex(span.full_id)
    ctx.localEndpoint = ENDPOINT_JS
end

--同步导出一批：编码 -> 回收 span -> 发送（业务路径在导出协程中调用）
function TraceExporter:flush()
    local active = self.active
    local count = #active
    if count == 0 then
        return false
    end
    --切换收集槽，编码/发送期间新 span 进入新的 active
    self.active = self.spare
    self.spare = active

    local use_pb = self.pb_url ~= nil
    local fill = use_pb and fill_pb_ctx or fill_js_ctx
    local ctxs = self.ctxs
    for i = 1, count do
        local span = active[i]
        local ctx = span.ctx
        tclean(ctx)
        fill(ctx, span)
        ctxs[i] = ctx
    end
    local data
    if use_pb then
        self.req_buf.spans = ctxs
        data = pb_encode("zipkin.spans", self.req_buf)
        self.req_buf.spans = nil
    else
        data = json.encode(ctxs, false, false)
    end
    --编码完成即可回收 span 与数组引用（发送只持 encoded string）
    for i = 1, count do
        ctxs[i] = nil
        local span = active[i]
        active[i] = nil
        Span.release(span)
    end
    --发送
    local url = use_pb and self.pb_url or self.js_url
    local headers = use_pb and { ["Content-Type"] = "application/x-protobuf" } or { ["Content-Type"] = "application/json" }
    local ok, status, res = http_client:call_post(url, data, headers)
    if not ok or (type(status) == "number" and status >= 300) then
        local now = quanta.now
        if not self.err_time or now - self.err_time >= LOG_INTERVAL_S then
            self.err_time = now
            log_err("[TraceExporter][flush] send failed, count:{}, status:{}, res:{}", count, status, res or ok)
        else
            log_debug("[TraceExporter][flush] send failed, count:{}, status:{}, res:{}", count, status, res or ok)
        end
        return false
    end
    self.err_time = nil
    log_debug("[TraceExporter][flush] send success, count:{}", count)
    return true
end

quanta.trace_exporter = TraceExporter()
return quanta.trace_exporter
