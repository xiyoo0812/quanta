--trace.lua
local co_running    = coroutine.running

local CHAIN_INFOS   = quanta.init("CHAIN_INFOS")

local function new_chain(span_id, trace_id)
    local Chain = import("feature/chain.lua")
    return Chain.acquire(span_id, trace_id)
end

function quanta.new_trace()
    return new_chain(0)
end

function quanta.bind_trace(chain, co)
    if chain then
        CHAIN_INFOS[co] = chain
        chain:set_co(co)
        --fork 协程持有的 chain 在协程结束时由 thread_mgr 调 output 回收
        chain.forked = true
    end
end

function quanta.traceing(name)
    local co = co_running()
    local chain = CHAIN_INFOS[co]
    if not chain then
        chain = new_chain(0)
        CHAIN_INFOS[co] = chain
        chain:set_co(co)
    end
    local Span = import("feature/span.lua")
    return Span.acquire(name, chain)
end

function quanta.extract_trace()
    local chain = CHAIN_INFOS[co_running()]
    if chain then
        return chain.id, chain.span_id
    end
    return 0, 0
end

function quanta.resume_trace(trace_id, span_id)
    if trace_id > 0 then
        return new_chain(span_id, trace_id)
    end
end

function quanta.trace_id()
    local chain = CHAIN_INFOS[co_running()]
    if chain then
        return chain.hex
    end
    return ""
end
