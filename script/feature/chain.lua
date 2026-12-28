--chain.lua
--链路对象池化：不再累积 spans，span 关闭时直接进入异步批量导出队列
--root 结束（同进程链路）或 fork 协程结束（跨进程链路）时清理协程绑定并回收 chain

local tremove       = table.remove
local new_guid      = luakit.guid_new
local guid_time     = luakit.guid_time
local guid_totrace  = luakit.guid_totrace

local SERV_ID       = quanta.service
local SERV_IDX      = quanta.index

local CHAIN_INFOS   = quanta.get("CHAIN_INFOS")
local TraceExporter = import("feature/trace_exporter.lua")

local chain_pool = {}

local Chain = class()
local prop = property(Chain)
prop:reader("id", nil)          --id
prop:reader("hex", nil)         --hex
prop:reader("bin", nil)         --bin
prop:reader("time", nil)        --time
prop:reader("span_id", nil)     --span_id
prop:reader("forked", false)    --是否由 fork 协程持有（结束时由 thread_mgr 走 output 回收）
prop:reader("released", false)  --是否已回收
prop:accessor("co", nil)        --co

function Chain:__init(span_id, chain_id)
    --池化空构造（由 acquire 调 init_chain 初始化）
    if span_id == nil and chain_id == nil then
        return
    end
    self:init_chain(span_id or 0, chain_id)
end

--初始化/复用 chain
function Chain:init_chain(span_id, chain_id)
    self.id = chain_id or new_guid(SERV_ID, SERV_IDX)
    self.hex, self.bin = guid_totrace(self.id)
    self.time = guid_time(self.id)
    self.span_id = span_id
    self.co = nil
    self.forked = false
    self.released = false
end

--从池获取 chain（span_id: 父 span，chain_id: 0/nil 表示新链路）
local function acquire(span_id, chain_id)
    local chain = tremove(chain_pool)
    if not chain then
        chain = Chain()
    end
    chain:init_chain(span_id or 0, chain_id)
    return chain
end

Chain.acquire = acquire

--span 关闭后入队；root span 结束时收尾
function Chain:push(span)
    TraceExporter:push(span)
    if self.span_id == 0 then
        self:end_trace()
    end
end

--同进程链路结束（root span 关闭）
function Chain:end_trace()
    local co = self.co
    if co then
        CHAIN_INFOS[co] = nil
    end
    --fork 协程持有的 chain 在协程结束时由 thread_mgr 调 output 回收，避免重复回收
    if not self.forked then
        self:release()
    end
end

--thread_mgr fork 协程结束时的收尾入口
function Chain:output()
    local co = self.co
    if co then
        CHAIN_INFOS[co] = nil
    end
    self:release()
end

--回收 chain 回池
function Chain:release()
    if self.released then
        return
    end
    self.released = true
    self.co = nil
    self.forked = false
    self.id = nil
    self.hex = nil
    self.bin = nil
    self.time = nil
    self.span_id = nil
    chain_pool[#chain_pool + 1] = self
end

return Chain
