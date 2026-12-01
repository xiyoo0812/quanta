-- planner.lua
-- A* 反向搜索（效果驱动）：从 desired 往回推，纯函数，不修改 world、不调用回调
-- 支持：
--   1. 布尔/字符串精确条件 + 数字数量下限条件
--   2. effects 设置布尔事实、produce 累加数量、input 消耗数量
--   3. 同一动作在计划中可执行多次（repeat_count），次数由需求量 / 单次产出推导
--   4. 资源预算：consume 按 repeat 累计，超预算的分支直接剪掉
local util = require("goap.util")
local condition = require("goap.condition")

local Planner = {}
Planner.__index = Planner

local function satisfied(needs, world)
    return condition.match(needs, world.records)
end

local function add_spent(spent, consume, times)
    local r = {}
    for k, v in pairs(spent) do r[k] = v end
    for k, v in pairs(consume or {}) do r[k] = (r[k] or 0) + v * times end
    return r
end

-- 上限来源：budget 显式指定优先；否则从 world 的剩余资源读取（world 中没有该键则不约束）
local function within_budget(spent, budget, world)
    for res, amount in pairs(spent) do
        local limit = budget and budget[res]
        if limit == nil and world then limit = world:get(res) end
        if type(limit) == "number" then
            if amount > limit then return false end
        elseif type(limit) == "function" then
            if not limit(amount) then return false end
        end
    end
    return true
end

function Planner.new(actions, opts)
    opts = opts or {}
    local self = setmetatable({}, Planner)
    self.actions = actions or {}
    self.max_expand = opts.max_expand or 500
    self.max_repeat = opts.max_repeat or 8
    self.min_cost = math.huge
    self.max_effects = 1
    self.max_produce = {}
    for _, a in ipairs(self.actions) do
        local cost = a.cost or 1
        if cost < self.min_cost then self.min_cost = cost end
        local n = util.count(a.effects or {}) + util.count(a.produce or {})
        if n > self.max_effects then self.max_effects = n end
        for k, amount in pairs(a.produce or {}) do
            if amount > (self.max_produce[k] or 0) then self.max_produce[k] = amount end
        end
    end
    if self.min_cost == math.huge or self.min_cost <= 0 then self.min_cost = 1 end
    return self
end

-- budget: { gold = 100, days_left = 5 } 或 { gold = function(v) return v <= 100 end }
function Planner:plan(world, desired, budget)
    budget = budget or {}
    local start_needs = condition.facts(desired)
    local open = { { needs = start_needs, spent = {}, g = 0, f = self:_h(start_needs), plan = {}, used = {} } }
    local best_g = { [self:_signature(start_needs, {}, {})] = 0 }
    local expanded = 0

    while #open > 0 and expanded < self.max_expand do
        table.sort(open, function(a, b) return a.f < b.f end)
        local node = table.remove(open, 1)
        expanded = expanded + 1

        if satisfied(node.needs, world) and within_budget(node.spent, budget, world) then
            local result = {}
            for i = #node.plan, 1, -1 do result[#result + 1] = node.plan[i] end
            self.last_expanded = expanded
            return result, node.spent
        end

        for _, action in ipairs(self.actions) do
            local name = action.name or "anonymous"
            if (node.used[name] or 0) < self.max_repeat then
                local new_needs, times = self:_reverse_apply(node.needs, action)
                if new_needs then
                    local new_spent = add_spent(node.spent, action.consume, times)
                    if within_budget(new_spent, budget, world) then
                        local new_g = node.g + (action.cost or 1) * times
                        local new_used = util.copy(node.used)
                        new_used[name] = (new_used[name] or 0) + 1
                        local sig = self:_signature(new_needs, new_spent, new_used)
                        if not best_g[sig] or new_g < best_g[sig] then
                            best_g[sig] = new_g
                            local new_plan = {}
                            for i, step in ipairs(node.plan) do new_plan[i] = step end
                            local step = { action = action, repeat_count = times, name = name }
                            setmetatable(step, { __index = action })
                            new_plan[#new_plan + 1] = step
                            open[#open + 1] = {
                                needs = new_needs,
                                spent = new_spent,
                                g = new_g,
                                f = new_g + self:_h(new_needs),
                                plan = new_plan,
                                used = new_used,
                            }
                        end
                    end
                end
            end
        end
    end
    self.last_expanded = expanded
    return nil
end

function Planner:_signature(needs, spent, used)
    return util.signature(needs) .. "|" .. util.signature(spent) .. "|" .. util.signature(used)
end

-- 启发式：把数量需求折算成"至少还要执行几次动作"，乘以最小 cost
function Planner:_h(needs)
    local units = 0
    for k, v in pairs(needs) do
        if type(v) == "number" and v > 0 then
            units = units + math.ceil(v / (self.max_produce[k] or 1))
        else
            units = units + 1
        end
    end
    if units == 0 then return 0 end
    return math.ceil(units / self.max_effects) * self.min_cost
end

-- 反向应用一个动作：
--   produce/effects 中至少有一项能满足当前需求；
--   数量产出的执行次数取 ceil(需求量 / 单次产出) 的最大值；
--   前件与 input 按该次数累加进新需求。
-- 返回 new_needs, times；若动作有冲突或无贡献则返回 nil。
function Planner:_reverse_apply(needs, action)
    local new_needs = {}
    for k, v in pairs(needs) do new_needs[k] = v end

    local produce = action.produce or {}
    local effects = action.effects or {}
    local times = nil
    local contributed = {}

    for k, amount in pairs(produce) do
        local need = new_needs[k]
        local nd = need ~= nil and condition.need_of(need) or nil
        if nd and nd.kind == "min" and nd.value > 0 and amount > 0 then
            local n = math.ceil(nd.value / amount)
            times = times and math.max(times, n) or n
            contributed[k] = true
        elseif nd and nd.kind == "exact" and amount > 0 then
            local n = math.ceil(nd.value / amount)
            times = times and math.max(times, n) or n
            contributed[k] = true
        end
    end

    for k, v in pairs(effects) do
        local need = new_needs[k]
        if need ~= nil then
            local nd = condition.need_of(need)
            if v == util.DEL then
                -- 效果是删除：需求必须是「缺失」才可能被满足
                if nd.kind ~= "del" then return nil end
            elseif nd.kind == "del" then
                return nil                      -- 需求是缺失，但效果是赋值，不可能
            elseif nd.kind == "opaque" then
                return nil                      -- >/</<=/~= 无法反向规划
            elseif nd.kind == "exact" then
                if nd.value ~= v then return nil end
            elseif nd.kind == "min" then
                -- 效果把值设为 v，若 v 不满足下限就不可能（除非其它动作产出）
                if type(v) == "number" and v < nd.value then return nil end
            end
            times = times and math.max(times, 1) or 1
            contributed[k] = true
        end
    end

    if not times then return nil end

    -- 扣掉已满足的需求（produce 累加）
    for k, amount in pairs(produce) do
        local need = new_needs[k]
        if need ~= nil then
            local nd = condition.need_of(need)
            if nd.kind == "min" or nd.kind == "exact" then
                local left = nd.value - amount * times
                if left <= 0 then new_needs[k] = nil else new_needs[k] = left end
            end
        end
    end
    for k in pairs(contributed) do
        if effects[k] ~= nil then new_needs[k] = nil end
    end

    -- 前件与物品消耗按次数放大，加入新的需求集
    for k, v in pairs(condition.facts(action.preconditions)) do
        local nd = condition.need_of(v)
        if nd.kind == "min" then
            -- 数值下限：按执行次数放大需求
            new_needs[k] = (new_needs[k] or 0) + nd.value * times
        elseif nd.kind == "exact" then
            if type(nd.value) == "number" then
                new_needs[k] = (new_needs[k] or 0) + nd.value * times
            else
                -- 非数字（bool/string）：精确值，不参与算术
                if new_needs[k] ~= nil and new_needs[k] ~= nd.value then return nil end
                new_needs[k] = nd.value
            end
        elseif nd.kind == "del" then
            if new_needs[k] ~= nil then return nil end
            new_needs[k] = util.DEL
        else
            -- opaque（>/</<=/~=）：保留原始条件，交给最终 satisfied 校验
            if new_needs[k] ~= nil and condition.normalize(new_needs[k]).op ~= condition.normalize(v).op then
                return nil
            end
            new_needs[k] = v
        end
    end
    for k, amount in pairs(action.input or {}) do
        new_needs[k] = (new_needs[k] or 0) + amount * times
    end

    -- 防循环：至少一条被贡献的需求必须真正减少
    local improved = false
    for k in pairs(contributed) do
        local before = needs[k]
        local after = new_needs[k]
        if after == nil then
            improved = true
        elseif type(before) == "number" and type(after) == "number" and after < before then
            improved = true
        end
    end
    if not improved then return nil end

    return new_needs, times
end

return Planner
