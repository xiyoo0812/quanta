-- condition.lua
-- 条件模型：支持比较运算符，例如 { wood = 2 }（兼容旧写法，等价于 { wood = { op = ">=", value = 2 } }）；
-- 条件值可写成 { op = ">"|"<"|">="|"<="|"~="|"=", value = x } 以表达更精确的约束；
-- DEL 表示事实缺失；_check 谓词只作为运行时守卫，不参与规划反推。
local util = require("goap.util")
local M = {}

local PREDICATE = "_check"
M.PREDICATE = PREDICATE

-- 允许的比较符；数字类型可用全部，其它类型只允许 = / ~=
M.OPS = { ">", "<", ">=", "<=", "~=", "=" }
M.OPS_NUMBER = { ">", "<", ">=", "<=", "~=", "=" }
M.OPS_OTHER = { "=", "~=" }

-- 规范化条件值：{ op=..., value=... } 原样返回；裸数字 -> {op=">=", value=n}；其余 -> {op="=", value=v}
function M.normalize(expected)
    if type(expected) == "table" and expected.op ~= nil then
        return { op = tostring(expected.op), value = expected.value }
    end
    if expected == util.DEL then return { op = "=", value = util.DEL } end
    if type(expected) == "number" then return { op = ">=", value = expected } end
    return { op = "=", value = expected }
end

-- 比较运算：actual/expect 都是数字时按 op 比较
local function compare(actual, op, expect)
    if op == "=" then return actual == expect end
    if op == "~=" then return actual ~= expect end
    if type(actual) ~= "number" or type(expect) ~= "number" then return false end
    if op == ">" then return actual > expect end
    if op == "<" then return actual < expect end
    if op == ">=" then return actual >= expect end
    if op == "<=" then return actual <= expect end
    return false
end

-- 统一的值匹配规则（支持 { op, value } 或裸值）
function M.matches(actual, expected)
    local n = M.normalize(expected)
    if n.value == util.DEL then
        -- DEL 语义：事实缺失。= 表示缺失，~= 表示存在
        local missing = actual == nil
        return n.op == "~=" and not missing or n.op ~= "~=" and missing
    end
    return compare(actual, n.op, n.value)
end

function M.is_predicate(key)
    return key == PREDICATE
end

-- 只取键值事实，剔除谓词
function M.facts(cond)
    local r = {}
    if type(cond) ~= "table" then return r end
    for k, v in pairs(cond) do
        if k ~= PREDICATE then r[k] = v end
    end
    return r
end

-- 取谓词函数（可能多个：_check 支持函数或函数数组）
function M.predicates(cond)
    local r = {}
    if type(cond) ~= "table" then return r end
    local p = cond[PREDICATE]
    if type(p) == "function" then
        r[1] = p
    elseif type(p) == "table" then
        for i, f in ipairs(p) do
            if type(f) == "function" then r[#r + 1] = f end
        end
    end
    return r
end

-- 对 World 对象求值（含谓词），用于运行时守卫
function M.check(cond, world)
    if type(cond) ~= "table" then return true end
    for k, v in pairs(cond) do
        if k == PREDICATE then
            for _, f in ipairs(M.predicates(cond)) do
                if not f(world) then return false end
            end
        elseif not M.matches(world:get(k), v) then
            return false
        end
    end
    return true
end

-- 规划反推用的「需求量化」：>= 和 = 可折算成数量下限，其它比较符无法反向规划
-- 返回 { kind = "min"|"exact"|"del"|"opaque", value = n }
function M.need_of(expected)
    local n = M.normalize(expected)
    if n.value == util.DEL then return { kind = "del" } end
    if type(n.value) == "number" then
        if n.op == ">=" then return { kind = "min", value = n.value } end
        if n.op == "=" then return { kind = "exact", value = n.value } end
        if n.op == ">" then return { kind = "min", value = n.value + 1 } end   -- 严格大于 n 等价于 >= n+1（整数域）
        return { kind = "opaque" }        -- < / <= / ~= 无法反向规划
    end
    -- 非数字（bool / string）：= 是精确值，~= 无法反推
    if n.op == "=" then return { kind = "exact", value = n.value } end
    return { kind = "opaque" }
end

-- 对 World 对象求值（含谓词），用于运行时守卫
function M.match(cond, records)
    if type(cond) ~= "table" then return true end
    for k, v in pairs(cond) do
        if k ~= PREDICATE and not M.matches(records[k], v) then return false end
    end
    return true
end

return M
