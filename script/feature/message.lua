--message.lua
local rawget         = rawget
local setmetatable   = setmetatable

local thread_mgr     = quanta.get("thread_mgr")
local protobuf_mgr   = quanta.get("protobuf_mgr")

local FLAG_REQ       = luabus.proto_flag.REQ
local FLAG_RES       = luabus.proto_flag.RES
local RELAY_CLIENT   = luabus.relay_type.CLIENT

local Message = class()
local prop = property(Message)
prop:reader("len", 0)
prop:reader("flag", 0)
prop:reader("cmd_id", 0)
prop:reader("target_id", 0)
prop:reader("session_id", 0)
prop:reader("session", nil)
prop:reader("reply", false)
--request/response 由 luapb 缓存池提供，默认值改 nil 避免每包 deep_copy
prop:reader("request", nil)
prop:reader("response", nil)

--消息表由 luapb 缓存池创建并填好 header 字段，这里只补 Lua 侧字段和元表。
--不套完整 __vtbl：它带 __gc 会让 class.__count 变负，且 __addr 不存在。
local MESSAGE_MT = {
    __index = rawget(Message, "__vtbl"),
    __close = function(msg)
        Message.__defer(msg)
    end,
}

--兼容旧的直接构造（测试/特殊路径）；正常收包走 attach
function Message:__init(session, session_id, len, req, cmd_id, flag, target_id)
    self.session_id = session_id
    self.target_id = target_id
    self.session = session
    self.cmd_id = cmd_id
    self.request = req or {}
    self.response = {}
    self.flag = flag
    self.len = len
end

--把 luapb 缓存池的消息表接入 Message 类，返回的对象用 <close> 托管归还
function Message.attach(msg, session)
    msg.session = session
    msg.reply = false
    return setmetatable(msg, MESSAGE_MT)
end

function Message:lock(key, waiting)
    return thread_mgr:lock(key, waiting)
end

function Message:callback_code(code)
    if not self.response then
        return self:callback()
    end
    self.response.error_code = code
    self:callback()
end

function Message:callback()
    if not self.reply then
        self.reply = true
        if self.flag == FLAG_REQ and self.session_id > 0 then
            local callback_id = protobuf_mgr:callback_id(self.cmd_id)
            if callback_id and callback_id > 0 then
                self.session.call_client(callback_id, FLAG_RES, RELAY_CLIENT, self.session_id, self.target_id, self.response)
                return
            end
        end
    end
end

function Message:__defer()
    --先完成 RES 编码，再清 Lua 引用，最后归还整张消息表
    self:callback()
    self.session = nil
    self.reply = false
    protobuf_mgr:release(self.cmd_id, self)
end

return Message
