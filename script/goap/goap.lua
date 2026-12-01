-- goap.lua
-- GOAP 单例管理器
-- 职责：
--   1. load(config) 加载编辑器导出的工程配置（table 或 json 字符串）
--   2. run(goal, opts) 按目标求解动作路径，附带模拟执行轨迹与诊断
--   3. create_agent(opts) 用已加载配置构建运行时 Agent
-- 同时保留 World/Condition/Action/Goal/Planner/Agent 类型导出与工厂方法，
-- 旧代码 goap.new_world() / goap.Condition 等调用方式继续可用。
local util      = require("goap.util")

local World     = require("goap.world")
local Condition = require("goap.condition")
local Action    = require("goap.action")
local Goal      = require("goap.goal")
local Planner   = require("goap.planner")
local Agent     = require("goap.agent")

local pairs     = pairs
local ipairs    = ipairs
local type      = type
local tostring  = tostring
local sformat   = string.format

local DEL       = util.DEL
local DEL_TOKEN = "$del"

local GoapMgr = singleton()
local prop = property(GoapMgr)
prop:reader("config", nil)
prop:reader("facts", {})
prop:reader("actions", {})
prop:reader("action_map", {})
prop:reader("goals", {})
prop:reader("goal_map", {})
prop:reader("goal_templates", {})
prop:reader("scenes", {})
prop:reader("scene_list", {})
prop:reader("scene", nil)
prop:reader("default_scene", nil)
prop:reader("planner", nil)
prop:reader("world", nil)
prop:reader("scripts", {})
prop:reader("diagnostics", {})
prop:reader("loaded", false)

-- 类型与常量导出（实例通过 __index 访问）
GoapMgr.World = World
GoapMgr.Condition = Condition
GoapMgr.Action = Action
GoapMgr.Goal = Goal
GoapMgr.Planner = Planner
GoapMgr.Agent = Agent
GoapMgr.DEL = DEL

----------------------------------------------------------------------
-- 编辑器配置编解码
----------------------------------------------------------------------
local function decode_value(v)
    if v == DEL_TOKEN then return DEL end
    return v
end

local function encode_value(v)
    if v == DEL then return DEL_TOKEN end
    return v
end

local function warn(diags, fmt, ...)
    diags[#diags + 1] = { level = "warning", msg = sformat(fmt, ...) }
end
-- 配置错误（比 warning 更严重，前端会红色显示）
local function diagerr(diags, fmt, ...)
    diags[#diags + 1] = { level = "error", msg = sformat(fmt, ...) }
end

-- 把编辑器键值表转成运行时表（$del -> DEL 哨兵）
local function decode_map(src, diags, where)
    local r = {}
    if type(src) ~= "table" then return r end
    for k, v in pairs(src) do
        if type(k) ~= "string" then
            warn(diags, "%s: fact key must be a string (%s)", where, tostring(k))
        else
            r[k] = decode_value(v)
        end
    end
    return r
end

local function encode_map(src)
    local r = {}
    for k, v in pairs(src or {}) do r[k] = encode_value(v) end
    return r
end

-- 脚本钩子只存 id，加载时从注册表取函数；也允许测试直接传函数
local function resolve_hook(id, scripts, diags, where)
    if id == nil or id == "" then return nil end
    if type(id) == "function" then return id end
    local func = scripts[id]
    if type(func) ~= "function" then
        warn(diags, "%s: script '%s' is not registered", where, tostring(id))
        return nil
    end
    return func
end

local ACTION_HOOKS = { "on_start", "on_update", "on_stop", "can_run", "_check" }
local GOAL_HOOKS   = { "on_achieved", "on_failed" }

local function build_action(raw, scripts, diags)
    if type(raw) ~= "table" or type(raw.name) ~= "string" or raw.name == "" then
        return nil
    end
    local where = "action " .. raw.name
    local cfg = {
        name = raw.name,
        cost = raw.cost or 1,
        preconditions = decode_map(raw.preconditions, diags, where),
        effects       = decode_map(raw.effects, diags, where),
        produce       = decode_map(raw.produce, diags, where),
        input         = decode_map(raw.input, diags, where),
        consume       = decode_map(raw.consume, diags, where),
    }
    local hooks = raw.hooks or {}
    for _, key in ipairs(ACTION_HOOKS) do
        cfg[key] = resolve_hook(hooks[key], scripts, diags, where .. "." .. key)
    end
    -- _check 作为运行时谓词，写入 preconditions（Action.new 会处理 can_run）
    if cfg._check and cfg.preconditions[Condition.PREDICATE] == nil then
        cfg.preconditions[Condition.PREDICATE] = cfg._check
    end
    cfg._check = nil
    return Action.new(cfg)
end

local function build_goal(raw, scripts, diags)
    if type(raw) ~= "table" or type(raw.name) ~= "string" or raw.name == "" then
        return nil
    end
    local where = "goal " .. raw.name
    local cfg = {
        name        = raw.name,
        priority    = raw.priority or 0,
        desired     = decode_map(raw.desired, diags, where),
        budget      = decode_map(raw.budget, diags, where),
        min_runtime = raw.min_runtime or 0,
        enabled     = raw.enabled ~= false,
    }
    local hooks = raw.hooks or {}
    for _, key in ipairs(GOAL_HOOKS) do
        cfg[key] = resolve_hook(hooks[key], scripts, diags, where .. "." .. key)
    end
    return Goal.new(cfg), cfg
end

----------------------------------------------------------------------
-- 生命周期
----------------------------------------------------------------------
function GoapMgr:__init()
    self.config = nil
    self.facts = {}
    self.actions = {}
    self.action_map = {}
    self.goals = {}
    self.goal_map = {}
    self.goal_templates = {}
    self.scenes = {}
    self.scene_list = {}
    self.scene = nil
    self.default_scene = nil
    self.planner = nil
    self.world = nil
    self.scripts = {}
    self.diagnostics = {}
    self.loaded = false
end

-- 注册脚本钩子：load 时按 id 解析，避免把函数写进可序列化配置
function GoapMgr:register_script(id, func)
    if type(id) == "table" then
        for k, f in pairs(id) do self.scripts[k] = f end
        return true
    end
    if type(id) ~= "string" or type(func) ~= "function" then return false end
    self.scripts[id] = func
    return true
end

function GoapMgr:register_scripts(map)
    return self:register_script(map)
end

-- 静态校验：只产生告警，不阻断加载
function GoapMgr:validate(diags)
    local declared = self.facts
    local function check_keys(where, t)
        for k in pairs(t or {}) do
            if not declared[k] then
                warn(diags, "%s: fact '%s' is not declared in facts", where, tostring(k))
            end
        end
    end
    for _, a in ipairs(self.actions) do
        local where = "action " .. a.name
        check_keys(where, a.preconditions)
        check_keys(where, a.effects)
        check_keys(where, a.produce)
        check_keys(where, a.input)
        check_keys(where, a.consume)
        for k, v in pairs(a.effects or {}) do
            if type(v) == "number" then
                warn(diags, "%s: numeric effect '%s' cannot satisfy numeric needs, use produce", where, k)
            end
        end
    end
    -- 场景预算不能超过该事实的初始可用量：预算 10 金但初始只有 5 金属于配置错误
    for _, scene_name in ipairs(self.scene_list) do
        local scene = self.scenes[scene_name]
        for k, limit in pairs(scene.budget or {}) do
            if type(limit) == "number" then
                local init = self.facts[k] and self.facts[k].init
                if scene.world and scene.world[k] ~= nil then init = scene.world[k] end  -- 场景 world 覆盖 fact init
                if type(init) == "number" and limit > init then
                    diagerr(diags, "scene %s: budget '%s'=%s exceeds initial value %s",
                        tostring(scene_name), tostring(k), tostring(limit), tostring(init))
                end
            end
        end
    end
    for _, g in ipairs(self.goals) do
        check_keys("goal " .. g.name, g.desired)
        for k, need in pairs(g.desired or {}) do
            if type(need) == "number" then
                local covered = false
                for _, a in ipairs(self.actions) do
                    if (a.produce or {})[k] ~= nil then covered = true break end
                end
                if not covered then
                    warn(diags, "goal %s: numeric need '%s' has no produce action", g.name, k)
                end
            end
        end
    end
    return diags
end

-- 加载编辑器导出的工程配置
-- config 为 table（HTTP 层已解码）或 json 字符串（需要全局 json.decode）
function GoapMgr:load(config)
    if type(config) == "string" then
        local decoder = _G.json and _G.json.decode
        if not decoder then
            return false, "json decoder unavailable, pass a table instead"
        end
        local ok, res = pcall(decoder, config)
        if not ok or type(res) ~= "table" then
            return false, "invalid json config: " .. tostring(res)
        end
        config = res
    end
    if type(config) ~= "table" then
        return false, "config must be a table or json string"
    end

    local diags = {}
    local facts = {}
    for k, def in pairs(config.facts or {}) do
        if type(k) ~= "string" then
            warn(diags, "facts: key must be a string (%s)", tostring(k))
        elseif type(def) == "table" then
            facts[k] = {
                type = def.type or type(def.init),
                init = decode_value(def.init),
                desc = def.desc or "",
            }
        else
            facts[k] = { type = type(def), init = decode_value(def), desc = "" }
        end
    end

    local actions, action_map = {}, {}
    for _, raw in ipairs(config.actions or {}) do
        local action = build_action(raw, self.scripts, diags)
        if action then
            if action_map[action.name] then
                warn(diags, "action '%s' is duplicated", action.name)
            end
            actions[#actions + 1] = action
            action_map[action.name] = action
        else
            warn(diags, "action at index %d is invalid (missing name)", #actions + 1)
        end
    end

    local goals, goal_map, templates = {}, {}, {}
    for _, raw in ipairs(config.goals or {}) do
        local goal, tpl = build_goal(raw, self.scripts, diags)
        if goal then
            goals[#goals + 1] = goal
            goal_map[goal.name] = goal
            templates[goal.name] = tpl
        else
            warn(diags, "goal at index %d is invalid (missing name)", #goals + 1)
        end
    end

    local scenes, scene_list = {}, {}
    for i, raw in ipairs(config.scenes or {}) do
        local name = raw.name or ("scene" .. i)
        scenes[name] = {
            name = name,
            world = raw.world or {},
            goal = raw.goal,
            budget = raw.budget,
        }
        scene_list[#scene_list + 1] = name
    end
    if #scene_list == 0 then
        scenes.default = { name = "default", world = {} }
        scene_list[1] = "default"
    end

    local default_scene = config.default_scene or scene_list[1]
    if not scenes[default_scene] then
        warn(diags, "default_scene '%s' not found, fallback to '%s'", tostring(default_scene), scene_list[1])
        default_scene = scene_list[1]
    end

    self.config = config
    self.facts = facts
    self.actions = actions
    self.action_map = action_map
    self.goals = goals
    self.goal_map = goal_map
    self.goal_templates = templates
    self.scenes = scenes
    self.scene_list = scene_list
    self.default_scene = default_scene
    self.scene = scenes[default_scene]
    self.planner = Planner.new(actions, config.planner or {})
    self.world = self:make_world(default_scene)
    self.loaded = true
    self:validate(diags)
    self.diagnostics = diags
    return true, diags
end

-- 按场景构造世界：优先场景 world，缺省时用 facts.init，overrides 用于临时覆盖
function GoapMgr:make_world(scene_name, overrides)
    local world = World.new()
    local scene = self.scenes[scene_name or self.default_scene]
    if scene then
        for k, v in pairs(scene.world or {}) do
            if v ~= DEL_TOKEN then world:set(k, decode_value(v)) end
        end
    else
        for k, def in pairs(self.facts) do
            if def.init ~= nil and def.init ~= DEL then world:set(k, def.init) end
        end
    end
    for k, v in pairs(overrides or {}) do
        if v == DEL_TOKEN then world:set(k, nil) else world:set(k, decode_value(v)) end
    end
    return world
end

function GoapMgr:resolve_goal(goal)
    if type(goal) == "string" then
        local g = self.goal_map[goal]
        if not g then return nil, "unknown goal: " .. goal end
        return g, goal
    elseif type(goal) == "table" then
        if type(goal.name) == "string" and self.goal_map[goal.name] then
            return self.goal_map[goal.name], goal.name
        end
        local g = build_goal({ name = "ad_hoc", desired = goal }, self.scripts, {})
        return g, "ad_hoc"
    end
    return nil, "goal must be a name or a config table"
end

-- 无解诊断：给编辑器提示可能原因
function GoapMgr:diagnose(world, desired, budget)
    local hints = {}
    for k in pairs(desired or {}) do
        local covered = false
        for _, a in ipairs(self.actions) do
            if (a.produce or {})[k] ~= nil or (a.effects or {})[k] ~= nil then
                covered = true
                break
            end
        end
        if not covered then
            hints[#hints + 1] = "no action produces or sets fact '" .. tostring(k) .. "'"
        end
    end
    for res, limit in pairs(budget or {}) do
        if type(limit) == "number" and limit <= 0 then
            hints[#hints + 1] = "budget for '" .. tostring(res) .. "' is exhausted"
        end
    end
    if self.planner and self.planner.last_expanded and
        self.planner.last_expanded >= self.planner.max_expand then
        hints[#hints + 1] = "search hit max_expand, raise planner.max_expand"
    end
    if #hints == 0 then
        hints[1] = "preconditions unreachable under this world/budget, or max_repeat is too small"
    end
    return hints
end

-- 求解：传入目标（名称或配置），返回动作路径 + 消耗 + 模拟轨迹 + 诊断
function GoapMgr:run(goal, opts)
    if not self.loaded then
        return { ok = false, error = "config not loaded, call load() first" }
    end
    opts = opts or {}
    local g, goal_name = self:resolve_goal(goal)
    if not g then
        return { ok = false, error = goal_name }
    end
    local scene_name = opts.scene or self.default_scene
    local scene = self.scenes[scene_name]
    if not scene then
        return { ok = false, error = "unknown scene: " .. tostring(scene_name) }
    end
    local world = self:make_world(scene_name, opts.world)
    -- 预算优先级：调用参数 > 场景 > 目标默认
    local budget = opts.budget
    if not budget and scene.budget and next(scene.budget) then budget = scene.budget end
    if not budget then budget = g.budget or {} end
    local plan, spent = self.planner:plan(world, g.desired, budget)

    local result = {
        ok           = plan ~= nil,
        goal         = goal_name,
        scene        = scene_name,
        budget       = encode_map(budget),
        desired      = encode_map(g.desired),
        world_before = world:snapshot(),
        plan         = {},
        spent        = spent or {},
        trace        = {},
        expanded     = self.planner.last_expanded or 0,
        max_expand   = self.planner.max_expand,
        diagnostics  = self.diagnostics,
        error        = nil,
    }
    if not plan then
        result.error = "no plan found"
        result.hints = self:diagnose(world, g.desired, budget)
        return result
    end

    for i, step in ipairs(plan) do
        local action = step.action or step
        local times = step.repeat_count or 1
        result.plan[i] = {
            name            = step.name,
            repeat_count    = times,
            cost            = (action.cost or 1) * times,
            preconditions   = encode_map(action.preconditions),
            effects         = encode_map(action.effects),
            produce         = encode_map(action.produce),
            input           = encode_map(action.input),
            consume         = encode_map(action.consume),
        }
    end

    -- 模拟执行（纯数据，不触发脚本钩子），供编辑器展示世界变化时间线
    local sim = self:make_world(scene_name, opts.world)
    for i, step in ipairs(plan) do
        local action = step.action or step
        local times = step.repeat_count or 1
        for _ = 1, times do
            for res, amount in pairs(action.consume or {}) do
                sim:set(res, (sim:get(res) or 0) - amount)
            end
            action:apply_input(sim)
            action:apply_produce(sim)
            action:apply_effects(sim)
        end
        result.trace[#result.trace + 1] = {
            step         = i,
            name         = step.name,
            repeat_count = times,
            world_after  = sim:snapshot(),
        }
    end
    result.world_after = sim:snapshot()
    return result
end

-- 用已加载配置构建运行时 Agent（goal 可取场景默认目标）
function GoapMgr:create_agent(opts)
    opts = opts or {}
    if not self.loaded then return nil, "config not loaded, call load() first" end
    local scene_name = opts.scene or self.default_scene
    local scene = self.scenes[scene_name]
    local world = self:make_world(scene_name, opts.world)
    local agent = Agent.new {
        world   = world,
        actions = self.actions,
        max_expand = opts.max_expand or (self.config.planner or {}).max_expand or 200,
        replan_cooldown = opts.replan_cooldown or 0,
        max_retries = opts.max_retries or 3,
    }
    local goal = opts.goal or (self.scenes[scene_name] and self.scenes[scene_name].goal)
    if goal then
        local g, err = self:resolve_goal(goal)
        if not g then return nil, err end
        local tpl = self.goal_templates[g.name]
        local cfg
        if tpl then
            cfg = {}
            for k, v in pairs(tpl) do cfg[k] = v end
        else
            cfg = { name = g.name, priority = g.priority, desired = g.desired, budget = g.budget }
        end
        if opts.budget then
            cfg.budget = opts.budget
        elseif scene and scene.budget and next(scene.budget) then
            cfg.budget = scene.budget
        end
        agent:add_goal(cfg)
    end
    return agent
end

-- 编辑器/接口用的配置摘要
function GoapMgr:summary()
    local action_names, goal_names, script_ids = {}, {}, {}
    for _, a in ipairs(self.actions) do action_names[#action_names + 1] = a.name end
    for _, g in ipairs(self.goals) do goal_names[#goal_names + 1] = g.name end
    for id in pairs(self.scripts) do script_ids[#script_ids + 1] = id end
    return {
        loaded = self.loaded,
        name = self.config and self.config.name or nil,
        schema = self.config and self.config.schema or nil,
        default_scene = self.default_scene,
        scenes = self.scene_list,
        actions = action_names,
        goals = goal_names,
        scripts = script_ids,
        facts = self.facts,
        diagnostics = self.diagnostics,
    }
end

----------------------------------------------------------------------
-- 兼容旧 API 的工厂方法
----------------------------------------------------------------------
function GoapMgr:new_world() return World.new() end
function GoapMgr:new_action(config) return Action.new(config) end
function GoapMgr:new_goal(config) return Goal.new(config) end
function GoapMgr:new_planner(actions, opts) return Planner.new(actions, opts) end
function GoapMgr:new_agent(opts) return Agent.new(opts) end

-- 单例注册：quanta.goap_mgr 供服务侧取用，_G.goap 保持旧调用方式
local mgr = GoapMgr()
if _G.quanta then _G.quanta.goap_mgr = mgr end
_G.goap = mgr
return mgr
