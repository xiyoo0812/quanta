-- world.lua
-- 世界状态：键值事实表 + 变更通知 + 快照
local util = require("goap.util")

local World = {}
World.__index = World

function World.new()
    local self = setmetatable({}, World)
    self.records = {}
    self.listeners = {}
    self.all_listeners = {}
    return self
end

function World:get(key)
    return self.records[key]
end

function World:check(key, value)
    local v = self.records[key]
    if value == nil or value == util.DEL then return v == nil end
    if type(value) == "number" then
        return type(v) == "number" and v >= value
    end
    return v == value
end

-- 值变化才写回并通知。value 为 nil 表示删除事实。
function World:set(key, value)
    local old = self.records[key]
    if old == value then return false end
    self.records[key] = value
    self:_notify(key, old, value)
    return true
end

function World:snapshot()
    return util.copy(self.records)
end

function World:restore(snap)
    self.records = util.copy(snap or {})
end

function World:watch(key, cb)
    local set = self.listeners[key]
    if not set then set = {}; self.listeners[key] = set end
    set[cb] = true
end

function World:unwatch(key, cb)
    local set = self.listeners[key]
    if set then set[cb] = nil end
end

function World:watch_all(cb)
    self.all_listeners[cb] = true
end

function World:unwatch_all(cb)
    self.all_listeners[cb] = nil
end

function World:_notify(key, old, value)
    local set = self.listeners[key]
    if set then
        for cb in pairs(util.copy(set)) do cb(key, old, value) end
    end
    for cb in pairs(util.copy(self.all_listeners)) do cb(key, old, value) end
end

return World
