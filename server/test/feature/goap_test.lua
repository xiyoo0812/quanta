-- goap_test.lua
-- GOAP 测试：按编辑器导出格式构建工程配置，通过单例管理器的 load/run/create_agent 调度
-- 配置结构与 tools/goap/editor.html 导出的存档格式一致
import("goap/goap.lua")

local TestCase   = import("test/case.lua")
local GoapTest   = class(TestCase)
local goap_mgr   = import("goap/goap.lua")

-- 编辑器导出格式：facts / actions / goals / scenes / default_scene / planner / layout
local EDITOR_CONFIG = {
    schema = 1,
    name = "craft",
    facts = {
        gold          = { type = "number", init = 30, desc = "金币" },
        days_left     = { type = "number", init = 5,  desc = "剩余天数" },
        wood          = { type = "number", init = 0,  desc = "木材" },
        iron_ore      = { type = "number", init = 0,  desc = "铁矿" },
        iron          = { type = "number", init = 0,  desc = "铁锭" },
        has_knife     = { type = "bool",   init = false, desc = "持有小刀" },
        monster_dead  = { type = "bool",   init = false, desc = "怪物已击杀" },
    },
    actions = {
        { name = "buy_knife", cost = 1,
          preconditions = {}, effects = { has_knife = true },
          produce = {}, input = {}, consume = { gold = 20 }, hooks = {} },
        { name = "craft_knife", cost = 1,
          preconditions = { wood = 2, iron = 3 }, effects = { has_knife = true },
          produce = {}, input = {}, consume = { gold = 1, days_left = 1 }, hooks = {} },
        { name = "gather_wood", cost = 1,
          preconditions = {}, effects = {}, produce = { wood = 3 },
          input = {}, consume = { gold = 1, days_left = 1 }, hooks = {} },
        { name = "buy_wood", cost = 1,
          preconditions = {}, effects = {}, produce = { wood = 1 },
          input = {}, consume = { gold = 3 }, hooks = {} },
        { name = "mine_iron_ore", cost = 1,
          preconditions = {}, effects = {}, produce = { iron_ore = 4 },
          input = {}, consume = { gold = 1, days_left = 1 }, hooks = {} },
        { name = "refine_iron", cost = 1,
          preconditions = {}, effects = {}, produce = { iron = 1 },
          input = { iron_ore = 5 }, consume = { gold = 1, days_left = 1 }, hooks = {} },
        { name = "buy_iron", cost = 1,
          preconditions = {}, effects = {}, produce = { iron = 1 },
          input = {}, consume = { gold = 5 }, hooks = {} },
        { name = "kill_monster", cost = 1,
          preconditions = { has_knife = true }, effects = { monster_dead = true },
          produce = {}, input = {}, consume = {}, hooks = {} },
    },
    goals = {
        { name = "kill_monster", priority = 10, enabled = true,
          desired = { monster_dead = true }, budget = {}, min_runtime = 0, hooks = {} },
    },
    scenes = {
        { name = "rich",  world = { gold = 30, days_left = 5 }, goal = "kill_monster",
          budget = { gold = 30, days_left = 5 } },
        { name = "poor",  world = { gold = 9,  days_left = 9 }, goal = "kill_monster",
          budget = { gold = 9,  days_left = 9 } },
        { name = "broke", world = { gold = 0,  days_left = 0 }, goal = "kill_monster",
          budget = { gold = 0,  days_left = 0 } },
    },
    default_scene = "rich",
    planner = { max_expand = 500 },
    layout = {},
}

-- 脚本钩子 / 静态校验用的第二份工程
local HOOK_CONFIG = {
    schema = 1, name = "hooks",
    facts = { temp = { type = "bool", init = false } },
    actions = {
        { name = "clear_temp", cost = 1,
          preconditions = {}, effects = { temp = true },
          produce = {}, input = {}, consume = {},
          hooks = { can_run = "shop_open", on_start = "mark_start" } },
        { name = "bad_numeric", cost = 1,
          preconditions = {}, effects = { wood = 5 },
          produce = {}, input = {}, consume = {}, hooks = {} },
    },
    goals = {
        { name = "remove_temp", priority = 1, enabled = true,
          desired = { temp = true }, budget = {}, min_runtime = 0,
          hooks = { on_achieved = "mark_achieved" } },
    },
    scenes = { { name = "default", world = { temp = false }, goal = "remove_temp" } },
    default_scene = "default",
    planner = { max_expand = 100 },
    layout = {},
}

-- 运行时边界：优先级 / 世界变化重规划 / 失败重试
local AGENT_CONFIG = {
    schema = 1, name = "agent_edges",
    facts = {
        low     = { type = "bool", init = false },
        high    = { type = "bool", init = false },
        wood    = { type = "bool", init = false },
        has_axe = { type = "bool", init = false },
        done    = { type = "bool", init = false },
    },
    actions = {
        { name = "do_low",  cost = 1, preconditions = {}, effects = { low = true },
          produce = {}, input = {}, consume = {}, hooks = {} },
        { name = "do_high", cost = 1, preconditions = {}, effects = { high = true },
          produce = {}, input = {}, consume = {}, hooks = {} },
        { name = "chop",    cost = 1, preconditions = { has_axe = true }, effects = { wood = true },
          produce = {}, input = {}, consume = {}, hooks = {} },
        { name = "flaky",   cost = 1, preconditions = {}, effects = { done = true },
          produce = {}, input = {}, consume = {}, hooks = { on_update = "flaky_fail" } },
    },
    goals = {
        { name = "low",        priority = 1,  enabled = true, desired = { low = true },
          budget = {}, min_runtime = 0, hooks = {} },
        { name = "high",       priority = 10, enabled = true, desired = { high = true },
          budget = {}, min_runtime = 0, hooks = {} },
        { name = "get_wood",   priority = 5,  enabled = true, desired = { wood = true },
          budget = {}, min_runtime = 0, hooks = {} },
        { name = "retry_goal", priority = 1,  enabled = true, desired = { done = true },
          budget = {}, min_runtime = 0, hooks = { on_failed = "flaky_failed" } },
    },
    scenes = {
        { name = "default", world = {},                goal = "high" },
        { name = "chop",    world = { has_axe = true }, goal = "get_wood" },
        { name = "retry",   world = {},                goal = "retry_goal" },
    },
    default_scene = "default",
    planner = { max_expand = 100 },
    layout = {},
}

function GoapTest:run()
    ------------------------------------------------------------------
    --1. 管理器 load：编辑器导出配置加载与摘要
    ------------------------------------------------------------------
    local ok, diags = goap_mgr:load(EDITOR_CONFIG)
    self:check_true("load editor config", ok, ok and true or diags)
    self:check_equal("load has no warnings", #diags, 0)
    local summary = goap_mgr:summary()
    self:check_true("manager is loaded", summary.loaded)
    self:check_equal("config name", summary.name, "craft")
    self:check_equal("actions loaded", #summary.actions, 8)
    self:check_equal("goals loaded", #summary.goals, 1)
    self:check_equal("scenes loaded", #summary.scenes, 3)
    self:check_equal("default scene", summary.default_scene, "rich")
    self:check_true("action map built", goap_mgr.action_map.buy_knife ~= nil)
    self:check_true("goal map built", goap_mgr.goal_map.kill_monster ~= nil)
    self:check_true("planner built", goap_mgr.planner ~= nil)
    self:check_equal("planner max_expand", goap_mgr.planner.max_expand, 500)

    ------------------------------------------------------------------
    --2. run：富裕预算走购买路径
    ------------------------------------------------------------------
    local rich = goap_mgr:run("kill_monster", { scene = "rich" })
    self:check_true("rich run ok", rich.ok, rich.error)
    self:check_equal("rich goal", rich.goal, "kill_monster")
    self:check_equal("rich scene", rich.scene, "rich")
    self:check_equal("rich plan steps", #rich.plan, 2)
    if #rich.plan == 2 then
        self:check_equal("rich plan first", rich.plan[1].name, "buy_knife")
        self:check_equal("rich plan last", rich.plan[2].name, "kill_monster")
        self:check_equal("rich first repeat", rich.plan[1].repeat_count, 1)
        self:check_equal("rich first consume gold", rich.plan[1].consume.gold, 20)
    end
    self:check_equal("rich spent gold", rich.spent.gold, 20)
    self:check_true("rich spends no days", rich.spent.days_left == nil)
    self:check_true("rich has trace", #rich.trace == 2)
    self:check_true("rich simulated goal", rich.world_after.monster_dead == true)
    self:check_equal("rich simulated gold", rich.world_after.gold, 10)
    self:check_true("rich expanded counted", rich.expanded > 0)

    ------------------------------------------------------------------
    --3. run：贫困预算走生产链（repeat_count 与预算消耗）
    ------------------------------------------------------------------
    local poor = goap_mgr:run("kill_monster", { scene = "poor" })
    self:check_true("poor run ok", poor.ok, poor.error)
    self:check_equal("poor plan steps", #poor.plan, 5)
    if #poor.plan == 5 then
        self:check_equal("poor plan first", poor.plan[1].name, "mine_iron_ore")
        self:check_equal("poor mine repeat", poor.plan[1].repeat_count, 4)
        self:check_equal("poor refine repeat", poor.plan[2].repeat_count, 3)
        self:check_equal("poor gather wood", poor.plan[3].name, "gather_wood")
        self:check_equal("poor craft knife", poor.plan[4].name, "craft_knife")
        self:check_equal("poor kill monster", poor.plan[5].name, "kill_monster")
    end
    self:check_equal("poor spent gold", poor.spent.gold, 9)
    self:check_equal("poor spent days", poor.spent.days_left, 9)
    self:check_true("poor trace steps", #poor.trace == 5)
    self:check_true("poor simulated goal", poor.world_after.monster_dead == true)

    ------------------------------------------------------------------
    --4. run：无预算无解 + 诊断；参数覆盖与临时目标
    ------------------------------------------------------------------
    local broke = goap_mgr:run("kill_monster", { scene = "broke" })
    self:check_true("broke has no plan", broke.ok == false, broke.error)
    self:check_equal("broke empty plan", #broke.plan, 0)
    self:check_equal("broke error", broke.error, "no plan found")
    self:check_true("broke hints", #broke.hints > 0)
    local override = goap_mgr:run("kill_monster", {
        scene = "broke",
        world = { gold = 30, days_left = 5 },
        budget = { gold = 30, days_left = 5 },
    })
    self:check_true("budget override changes result", override.ok, override.error)
    local adhoc = goap_mgr:run({ has_knife = true }, { scene = "rich" })
    self:check_true("ad-hoc desired goal", adhoc.ok, adhoc.error)
    self:check_equal("ad-hoc goal name", adhoc.goal, "ad_hoc")
    local unknown = goap_mgr:run("not_exist", { scene = "rich" })
    self:check_true("unknown goal rejected", unknown.ok == false, unknown.error)

    ------------------------------------------------------------------
    --5. create_agent：用管理器配置端到端执行计划
    ------------------------------------------------------------------
    local agent = goap_mgr:create_agent {
        scene = "rich", goal = "kill_monster", replan_cooldown = 0,
    }
    self:check_true("agent created", agent ~= nil, agent)
    local plan_text, achieved = "", false
    if agent then
        for _ = 1, 20 do
            agent:tick(0.1)
            if plan_text == "" then plan_text = agent:dump().plan end
            if agent.world:get("monster_dead") then achieved = true break end
        end
        self:check_true("agent achieved goal", achieved)
        self:check_equal("agent gold left", agent.world:get("gold"), 10)
        self:check_true("agent monster dead", agent.world:get("monster_dead") == true)
        self:check_true("dump contains plan", plan_text:find("buy_knife", 1, true) ~= nil, plan_text)
    end

    ------------------------------------------------------------------
    --6. 脚本钩子绑定 / 静态校验诊断
    ------------------------------------------------------------------
    local called = { shop = 0, start = 0, achieved = 0 }
    goap_mgr:register_script("shop_open", function() called.shop = called.shop + 1 return true end)
    goap_mgr:register_script("mark_start", function() called.start = called.start + 1 end)
    goap_mgr:register_script("mark_achieved", function() called.achieved = called.achieved + 1 end)
    local hok, hdiag = goap_mgr:load(HOOK_CONFIG)
    self:check_true("load hook config", hok, hdiag)
    local hw = goap_mgr:make_world("default")
    self:check_true("can_run invokes bound script", goap_mgr.action_map.clear_temp:can_run(hw))
    self:check_equal("bound script called", called.shop, 1)
    local diag_text = ""
    for _, d in ipairs(hdiag) do diag_text = diag_text .. d.msg .. "\n" end
    self:check_true("undeclared fact warning", diag_text:find("not declared", 1, true) ~= nil, diag_text)
    self:check_true("numeric effect warning", diag_text:find("numeric effect", 1, true) ~= nil, diag_text)

    local delres = goap_mgr:run("remove_temp", { scene = "default" })
    self:check_true("effect plan ok", delres.ok, delres.error)
    if delres.ok then
        self:check_equal("effect plan steps", #delres.plan, 1)
        self:check_true("effect applied in trace", delres.world_after.temp == true)
    end

    ------------------------------------------------------------------
    --7. 运行时边界：优先级 / 世界变化重规划 / 失败重试（均由管理器调度）
    ------------------------------------------------------------------
    local tries, failed = 0, 0
    goap_mgr:register_script("flaky_fail", function() tries = tries + 1 return "failure" end)
    goap_mgr:register_script("flaky_failed", function() failed = failed + 1 end)
    local aok = goap_mgr:load(AGENT_CONFIG)
    self:check_true("load agent config", aok)

    local pri = goap_mgr:create_agent { scene = "default", goal = "high", replan_cooldown = 0 }
    if pri then
        pri:add_goal { name = "low", priority = 1, desired = { low = true } }
        pri:tick(0.1)
        self:check_true("higher priority goal selected",
            pri.active_goal and pri.active_goal.name == "high",
            pri.active_goal and pri.active_goal.name)
    end

    local breaker = goap_mgr:create_agent { scene = "chop", goal = "get_wood", replan_cooldown = 0 }
    if breaker then
        breaker:tick(0.1)
        self:check_equal("action started", breaker.status, "running")
        breaker.world:set("has_axe", nil)
        self:check_true("precondition change marks dirty", breaker.dirty)
    end

    local retry = goap_mgr:create_agent {
        scene = "retry", goal = "retry_goal", replan_cooldown = 0, max_retries = 2,
    }
    if retry then
        for _ = 1, 10 do retry:tick(0.1) end
        self:check_equal("retry count reaches max", tries, 2)
        self:check_equal("goal failed callback", failed, 1)
    end
    ------------------------------------------------------------------
    --8. 条件比较符：>/</>=/<=/~/= 的匹配与规划行为
    ------------------------------------------------------------------
    do
        local ok2 = goap_mgr:load {
            schema = 1, name = "cmp", group = "test",
            facts = {
                wood = { type = "number", init = 5 },
                lv   = { type = "number", init = 3 },
                ok   = { type = "bool",   init = false },
            },
            actions = {
                { name = "chop", cost = 1, preconditions = {}, effects = {},
                  produce = { wood = 3 }, input = {}, consume = {}, hooks = {} },
                { name = "build", cost = 1,
                  preconditions = { wood = { op = ">=", value = 10 } },
                  effects = { ok = true }, produce = {}, input = {}, consume = {}, hooks = {} },
            },
            goals = { { name = "g", priority = 1, enabled = true,
                        desired = { ok = { op = "=", value = true } },
                        budget = {}, min_runtime = 0, hooks = {} } },
            scenes = { { name = "s", world = {}, budget = {} } },
            default_scene = "s", planner = { max_expand = 500 }, layout = {},
        }
        self:check_true("cmp config loaded", ok2)

        -- 裸值兼容：wood = 2 等价于 >= 2
        local cond = import("goap/condition.lua")
        self:check_true("bare number keeps >= semantics", cond.matches(3, 2))
        self:check_true("bare number below need", not cond.matches(1, 2))

        -- 各比较符的匹配语义
        self:check_true("op >= pass",  cond.matches(10, { op = ">=", value = 10 }))
        self:check_true("op > pass",   cond.matches(11, { op = ">",  value = 10 }))
        self:check_true("op > reject", not cond.matches(10, { op = ">", value = 10 }))
        self:check_true("op < pass",   cond.matches(9,  { op = "<",  value = 10 }))
        self:check_true("op <= pass",  cond.matches(10, { op = "<=", value = 10 }))
        self:check_true("op ~= pass",  cond.matches(11, { op = "~=", value = 10 }))
        self:check_true("op ~= reject", not cond.matches(10, { op = "~=", value = 10 }))
        self:check_true("op = bool pass", cond.matches(true, { op = "=", value = true }))
        self:check_true("op ~= bool pass", cond.matches(false, { op = "~=", value = true }))

        -- 规划：>= 能反推（chop 累加），<= 不能
        local r1 = goap_mgr:run("g", { scene = "s" })
        self:check_true("plan with >= works", r1.ok, r1.ok and true or r1.error)

        goap_mgr:load {
            schema = 1, name = "cmp2", group = "test",
            facts = { wood = { type = "number", init = 5 }, ok = { type = "bool", init = false } },
            actions = {
                { name = "chop", cost = 1, preconditions = {}, effects = {},
                  produce = { wood = 3 }, input = {}, consume = {}, hooks = {} },
                { name = "build", cost = 1,
                  preconditions = { wood = { op = "<=", value = 10 } },
                  effects = { ok = true }, produce = {}, input = {}, consume = {}, hooks = {} },
            },
            goals = { { name = "g", priority = 1, enabled = true,
                        desired = { ok = { op = "=", value = true } },
                        budget = {}, min_runtime = 0, hooks = {} } },
            scenes = { { name = "s", world = {}, budget = {} } },
            default_scene = "s", planner = { max_expand = 500 }, layout = {},
        }
        -- <= 无法反向规划，但初始 world 已满足（wood=5 <= 10），因此单步 build 即可
        local r2 = goap_mgr:run("g", { scene = "s" })
        self:check_true("plan with <= works when already satisfied", r2.ok, r2.ok and true or r2.error)
        if r2.ok then
            self:check_equal("plan with <= has single step", #r2.plan, 1)
            self:check_equal("plan with <= step is build", r2.plan[1].name, "build")
        end

        -- 把初值调到不满足（wood=20 > 10），此时 <= 无法通过任何动作达成 → 无解
        goap_mgr:load {
            schema = 1, name = "cmp3", group = "test",
            facts = { wood = { type = "number", init = 20 }, ok = { type = "bool", init = false } },
            actions = {
                { name = "chop", cost = 1, preconditions = {}, effects = {},
                  produce = { wood = 3 }, input = {}, consume = {}, hooks = {} },
                { name = "build", cost = 1,
                  preconditions = { wood = { op = "<=", value = 10 } },
                  effects = { ok = true }, produce = {}, input = {}, consume = {}, hooks = {} },
            },
            goals = { { name = "g", priority = 1, enabled = true,
                        desired = { ok = { op = "=", value = true } },
                        budget = {}, min_runtime = 0, hooks = {} } },
            scenes = { { name = "s", world = {}, budget = {} } },
            default_scene = "s", planner = { max_expand = 500 }, layout = {},
        }
        local r3 = goap_mgr:run("g", { scene = "s" })
        self:check_true("plan with <= cannot reverse when unmet", not r3.ok)

        -- 预算不足：应返回具体缺口（资源/限额/需求），不是笼统的 no plan
        goap_mgr:load {
            schema = 1, name = "budget", group = "test",
            facts = { gold = { type = "number", init = 10 },
                      knife = { type = "bool", init = false } },
            actions = {
                { name = "buy", cost = 1, preconditions = {}, effects = { knife = true },
                  produce = {}, input = {}, consume = { gold = 20 }, hooks = {} },
            },
            goals = { { name = "g", priority = 1, enabled = true,
                        desired = { knife = { op = "=", value = true } },
                        budget = {}, min_runtime = 0, hooks = {} } },
            scenes = { { name = "s", world = {}, budget = {} } },
            default_scene = "s", planner = { max_expand = 500 }, layout = {},
        }
        local rb = goap_mgr:run("g", { scene = "s" })
        self:check_true("budget shortage => no plan", not rb.ok)
        self:check_true("budget_short reported", rb.budget_short ~= nil)
        if rb.budget_short then
            self:check_equal("budget_short resource", rb.budget_short.resource, "gold")
            self:check_equal("budget_short need", rb.budget_short.need, 20)
            self:check_true("budget hint mentions resource",
                table.concat(rb.hints or {}, " "):find("gold", 1, true) ~= nil)
            self:check_true("budget hint mentions limit",
                table.concat(rb.hints or {}, " "):find("limit 10", 1, true) ~= nil)
        end

        -- 预算充足时不应误报
        goap_mgr:load {
            schema = 1, name = "budget_ok", group = "test",
            facts = { gold = { type = "number", init = 50 },
                      knife = { type = "bool", init = false } },
            actions = {
                { name = "buy", cost = 1, preconditions = {}, effects = { knife = true },
                  produce = {}, input = {}, consume = { gold = 20 }, hooks = {} },
            },
            goals = { { name = "g", priority = 1, enabled = true,
                        desired = { knife = { op = "=", value = true } },
                        budget = {}, min_runtime = 0, hooks = {} } },
            scenes = { { name = "s", world = {}, budget = {} } },
            default_scene = "s", planner = { max_expand = 500 }, layout = {},
        }
        local rok = goap_mgr:run("g", { scene = "s" })
        self:check_true("budget enough => plan ok", rok.ok, rok.ok and true or rok.error)
        self:check_true("no false budget_short", rok.budget_short == nil)
    end
end

return GoapTest
