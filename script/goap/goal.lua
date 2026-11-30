-- goal.lua
-- 目标定义：desired 事实 + 优先级 + 运行时守卫
local condition = require("goap.condition")

local Goal = {}
Goal.__index = Goal

function Goal.new(config)
    config = config or {}
    local self = setmetatable({}, Goal)
    self.name = config.name or "anonymous"
    self.priority = config.priority or 0
    self.desired = config.desired or {}
    self.budget = config.budget or nil
    self.min_runtime = config.min_runtime or 0
    self.enabled = config.enabled ~= false
    self.on_achieved = config.on_achieved
    self.on_failed = config.on_failed
    return self
end

function Goal:is_valid(world)
    for _, f in ipairs(condition.predicates(self.desired)) do
        if not f(world) then return false end
    end
    return true
end

function Goal:is_achieved(world)
    return condition.check(self.desired, world)
end

return Goal
