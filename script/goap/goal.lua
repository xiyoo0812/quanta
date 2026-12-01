-- goal.lua

local condition = import("goap/condition.lua")

local Goal = class()
local prop = property(Goal)
prop:reader("name", "anonymous")
prop:reader("priority", 0)
prop:reader("desired", {})
prop:reader("budget", nil)
prop:reader("enabled", nil)
prop:reader("min_runtime", nil)
prop:reader("on_achieved", nil)
prop:reader("on_failed", nil)
prop:reader("_unreachable", nil)   -- Agent 在无解时打标，世界变化后清除

function Goal:__init(config)
    self.name = config.name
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
