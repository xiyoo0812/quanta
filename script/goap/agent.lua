-- agent.lua
-- 运行时：目标仲裁 + A* 规划 + 动作状态机 + 事件驱动重规划（带节流）
local World = require("goap.world")
local Planner = require("goap.planner")
local Action = require("goap.action")
local Goal = require("goap.goal")
local condition = require("goap.condition")
local util = require("goap.util")

local Agent = {}
Agent.__index = Agent

function Agent.new(opts)
    opts = opts or {}
    local self = setmetatable({}, Agent)
    self.world = opts.world or World.new()
    self.actions = opts.actions or {}
    self.planner_opts = { max_expand = opts.max_expand or 200 }
    self.planner = Planner.new(self.actions, self.planner_opts)
    self.goals = {}
    self.active_goal = nil
    self.plan = {}
    self.plan_index = 0
    self.current_action = nil
    self._step_remaining = 0
    self.status = "idle"
    self.dirty = false
    self.time = 0
    self.last_replan = -math.huge
    self.replan_cooldown = opts.replan_cooldown or 0.1
    self.max_retries = opts.max_retries or 3
    self.retry_count = 0
    self.goal_start_time = 0

    self._on_change = function(key, old, value) self:_handle_change(key, old, value) end
    self.world:watch_all(self._on_change)
    return self
end

function Agent:add_goal(config)
    local goal = getmetatable(config) == Goal and config or Goal.new(config)
    self.goals[#self.goals + 1] = goal
    self.dirty = true
    return goal
end

function Agent:remove_goal(goal)
    for i, g in ipairs(self.goals) do
        if g == goal or g.name == goal then
            table.remove(self.goals, i)
            if self.active_goal == g then
                self.active_goal = nil
                self.dirty = true
            end
            return true
        end
    end
    return false
end

function Agent:register_action(config)
    local action = getmetatable(config) == Action and config or Action.new(config)
    self.actions[#self.actions + 1] = action
    self.planner = Planner.new(self.actions, self.planner_opts)
    return action
end

function Agent:tick(dt)
    dt = dt or 0
    self.time = self.time + dt
    if self.dirty and (self.time - self.last_replan) >= self.replan_cooldown then
        self:_replan()
    end
    if self.current_action then
        self:_update_action(dt)
    elseif not self.dirty and self.status == "idle" and self.plan_index < #self.plan then
        self:_start_next_action()
    end
end

function Agent:_select_goal()
    local best = nil
    for _, g in ipairs(self.goals) do
        if g.enabled and not g._unreachable and g:is_valid(self.world) and not g:is_achieved(self.world) then
            if not best or g.priority > best.priority then best = g end
        end
    end
    if best ~= self.active_goal then
        local held = self.active_goal and (self.time - self.goal_start_time) < self.active_goal.min_runtime
        if not held then
            self.active_goal = best
            self.goal_start_time = self.time
            self.retry_count = 0
        end
    end
end

function Agent:_replan()
    self.last_replan = self.time
    self:_stop_current_action("interrupt")
    self.current_action = nil
    self.status = "idle"
    self.plan = {}
    self.plan_index = 0
    self._step_remaining = 0
    self.dirty = false

    -- 按优先级依次尝试，跳过无解目标（世界变化后由 _handle_change 重新解锁）
    while true do
        self:_select_goal()
        if not self.active_goal then return end
        local plan, spent = self.planner:plan(self.world, self.active_goal.desired, self.active_goal.budget)
        if plan then
            self.plan = plan
            self.plan_spent = spent or {}
            return
        end
        self.active_goal._unreachable = true
        if self.active_goal.on_failed then
            pcall(self.active_goal.on_failed, self.active_goal, self, self.world)
        end
        self.active_goal = nil
    end
end

-- 扣除资源消耗，world 中对应键做减法
function Agent:_apply_consume(consume)
    for res, amount in pairs(consume or {}) do
        self.world:set(res, (self.world:get(res) or 0) - amount)
    end
end

function Agent:_start_next_action()
    local step = self.plan[self.plan_index + 1]
    if not step then
        self.plan = {}
        self.plan_index = 0
        self._step_remaining = 0
        return
    end
    local action = step.action or step
    local remaining = self._step_remaining
    if not remaining or remaining <= 0 then remaining = step.repeat_count or 1 end
    if not action:can_run(self.world) then
        self.dirty = true
        self.plan = {}
        self.plan_index = 0
        self._step_remaining = 0
        return
    end
    self._step_remaining = remaining
    self.current_action = action
    self.status = "running"
    if action.on_start then
        local ok, err = pcall(action.on_start, self, self.world)
        if not ok then print("[goap] on_start error: " .. tostring(err)) end
    end
end

function Agent:_update_action(dt)
    local action = self.current_action
    local result = "success"
    if action.on_update then
        local ok, res = pcall(action.on_update, self, self.world, dt)
        if ok then
            result = res or "running"
        else
            print("[goap] on_update error: " .. tostring(res))
            result = "failure"
        end
    end
    if result == "running" then return end

    self.current_action = nil
    self.status = "idle"
    if result == "success" then
        if action.on_stop then pcall(action.on_stop, self, self.world, "success") end
        self:_apply_consume(action.consume)
        action:apply_input(self.world)
        action:apply_produce(self.world)
        action:apply_effects(self.world)
        self.retry_count = 0
        self._step_remaining = (self._step_remaining or 1) - 1
        if self._step_remaining > 0 then
            -- 该步骤还要重复执行，plan_index 不前进
            return
        end
        self._step_remaining = 0
        self.plan_index = self.plan_index + 1
        if self.plan_index >= #self.plan then self:_goal_achieved() end
    else
        if action.on_stop then pcall(action.on_stop, self, self.world, "failure") end
        self.retry_count = self.retry_count + 1
        if self.retry_count >= self.max_retries then
            self:_goal_failed()
        else
            self.dirty = true
        end
    end
end

function Agent:_stop_current_action(reason)
    if self.current_action then
        if self.current_action.on_stop then
            pcall(self.current_action.on_stop, self, self.world, reason)
        end
        self.current_action = nil
    end
end

function Agent:_goal_achieved()
    local goal = self.active_goal
    if goal and goal.on_achieved then
        pcall(goal.on_achieved, goal, self, self.world)
    end
    self.active_goal = nil
    self.plan = {}
    self.plan_index = 0
    self._step_remaining = 0
    self.status = "idle"
    self.dirty = true
end

function Agent:_goal_failed()
    local goal = self.active_goal
    if goal then
        goal._unreachable = true
        if goal.on_failed then
            pcall(goal.on_failed, goal, self, self.world)
        end
    end
    self.active_goal = nil
    self.plan = {}
    self.plan_index = 0
    self._step_remaining = 0
    self.status = "idle"
    self.dirty = true
end

function Agent:_handle_change(key, old, value)
    for _, g in ipairs(self.goals) do
        if g._unreachable then
            g._unreachable = nil
            self.dirty = true
        end
    end
    if self.current_action then
        local pre = self.current_action.preconditions
        if pre[key] ~= nil and not condition.matches(value, pre[key]) then self.dirty = true end
        local need = self.current_action.input[key]
        if need and (type(value) ~= "number" or value < need) then self.dirty = true end
    end
    if self.active_goal and self.active_goal:is_achieved(self.world) then
        self.dirty = true
    end
end

function Agent:dump()
    local names = {}
    for i, step in ipairs(self.plan) do
        local times = step.repeat_count or 1
        names[i] = times > 1 and (step.name .. " x" .. times) or step.name
    end
    return {
        status = self.status,
        goal = self.active_goal and self.active_goal.name or nil,
        plan = table.concat(names, " -> "),
        current = self.current_action and self.current_action.name or nil,
        dirty = self.dirty,
        records = util.copy(self.world.records),
    }
end

return Agent
