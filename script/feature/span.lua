--span.lua
--Span 对象池化：对象与 tags/annotations/ctx 表复用，关闭时固化链路数据，脱离 chain 依赖

local tostring      = tostring
local mrandom       = qmath.random
local lnow_cs       = timer.now_cs
local tclean        = table.clean
local tremove       = table.remove

local span_pool = {}

local Span = class()
local prop = property(Span)
prop:reader("id", nil)              --id
prop:reader("name", nil)            --name
prop:reader("chain", nil)           --chain
prop:reader("parent_id", nil)       --parent_id
prop:reader("timestamp", nil)       --timestamp
prop:reader("annotations", {})      --annotations
prop:reader("tags", {})             --tags
prop:reader("ctx", {})              --复用的 zipkin 上下文表
prop:reader("duration", nil)        --耗时(us)
prop:reader("full_id", nil)         --固化后的 64 位 span id
prop:reader("full_parent_id", nil)  --固化后的 64 位 parent id
prop:reader("trace_bin", nil)       --固化：trace id 二进制
prop:reader("trace_hex", nil)       --固化：trace id 十六进制

function Span:__init(name, chain)
    --池化空构造时由 acquire 调用 init_span
    if name then
        self:init_span(name, chain)
    end
end

--初始化 span（新建与池复用共用）
function Span:init_span(name, chain)
    self.name = name
    self.chain = chain
    self.id = mrandom()
    self.timestamp = lnow_cs()
    self.parent_id = chain.span_id
    chain.span_id = self.id
    self.duration = nil
    self.full_id = nil
    self.full_parent_id = nil
    self.trace_bin = nil
    self.trace_hex = nil
end

--固化链路数据：之后的编码/发送只依赖本对象，不再依赖 chain
function Span:close_span(chain)
    local trace_time = chain.time
    local parent_id = self.parent_id
    self.duration = lnow_cs() - self.timestamp
    self.full_id = self.id << 32 | trace_time
    self.full_parent_id = parent_id ~= 0 and (parent_id << 32 | trace_time) or nil
    self.trace_bin = chain.bin
    self.trace_hex = chain.hex
end

function Span:__defer()
    local chain = self.chain
    if not chain then
        return
    end
    chain.span_id = self.parent_id
    self:close_span(chain)
    self.chain = nil
    chain:push(self)
end

function Span:add_tags(tags)
    for tag, value in pairs(tags or {}) do
        self.tags[tag] = tostring(value)
    end
end

function Span:add_tag(tag, value)
    self.tags[tag] = tostring(value)
end

function Span:add_annotation(value)
    local annotations = self.annotations
    annotations[#annotations + 1] = {
        value = tostring(value),
        timestamp = lnow_cs()
    }
end

--从池获取 span
local function acquire(name, chain)
    local span = tremove(span_pool)
    if not span then
        span = Span()
    end
    span:init_span(name, chain)
    return span
end

--回收 span（批量编码完成后调用）：清空容器但保留表对象
local function release(span)
    tclean(span.tags)
    tclean(span.annotations)
    span.id = nil
    span.name = nil
    span.chain = nil
    span.parent_id = nil
    span.timestamp = nil
    span.duration = nil
    span.full_id = nil
    span.full_parent_id = nil
    span.trace_bin = nil
    span.trace_hex = nil
    span_pool[#span_pool + 1] = span
end

--静态方法：Span.acquire(name, chain) / Span.release(span)
Span.acquire = acquire
Span.release = release

return Span
