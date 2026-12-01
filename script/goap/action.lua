-- action.lua
local condition = import("goap/condition.lua")

local Action = class()
local prop = property(Action)
prop:reader("name", "anonymous")
prop:reader("cost", 1)
prop:reader("preconditions", {})
prop:reader("effects", {})
prop:reader("consume", {})
prop:reader("produce", {})
prop:reader("input", {})

function Action:__init(config)
    self.name = config.name
    self.cost = config.cost or 1
    self.preconditions = config.preconditions or {}
    self.effects = config.effects or {}
    self.consume = config.consume or {}
    -- produce: 数量产出 { wood = 3 }；input: 物品消耗 { iron_ore = 5 }
    self.produce = config.produce or {}
    self.input = config.input or {}
    self.on_start = config.on_start
    self.on_update = config.on_update
    self.on_stop = config.on_stop
    if config.can_run and self.preconditions[condition.PREDICATE] == nil then
        self.preconditions[condition.PREDICATE] = config.can_run
    end
    return self
end

function Action:can_run(world)
    if not condition.check(self.preconditions, world) then return false end
    for k, amount in pairs(self.input) do
        if (world:get(k) or 0) < amount then return false end
    end
    return true
end

function Action:apply_effects(world)
    for k, v in pairs(self.effects) do
        world:set(k, v)
    end
end

-- 物品消耗：先扣 input，再累加 produce
function Action:apply_input(world)
    for k, amount in pairs(self.input) do
        local left = (world:get(k) or 0) - amount
        world:set(k, left > 0 and left or 0)
    end
end

function Action:apply_produce(world)
    for k, amount in pairs(self.produce) do
        world:set(k, (world:get(k) or 0) + amount)
    end
end

return Action
