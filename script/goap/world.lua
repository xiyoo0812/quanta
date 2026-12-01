-- world.lua
local tcopy = table.copy

local World = class()
local prop = property(World)
prop:reader("records", {})
prop:reader("listeners", {})
prop:reader("all_listeners", {})

function World:get(key)
    return self.records[key]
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
    return tcopy(self.records)
end

function World:restore(snap)
    self.records = tcopy(snap or {})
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
        for cb in pairs(tcopy(set)) do
            cb(key, old, value)
        end
    end
    for cb in pairs(tcopy(self.all_listeners)) do
        cb(key, old, value)
    end
end

return World
