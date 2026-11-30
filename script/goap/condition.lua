-- condition.lua
-- 条件模型：boolean/string 精确相等，number 表示数量下限，DEL 表示事实缺失；
-- _check 谓词只作为运行时守卫，不参与规划反推。
local util = require("goap.util")
local M = {}

local PREDICATE = "_check"
M.PREDICATE = PREDICATE

-- 统一的值匹配规则：
--   number -> actual >= expected（数量下限，nil 视为 0）
--   DEL    -> actual == nil
--   其他   -> 精确相等（boolean / string 等旧语义不变）
function M.matches(actual, expected)
    if expected == util.DEL then return actual == nil end
    if type(expected) == "number" then
        return type(actual) == "number" and actual >= expected
    end
    return actual == expected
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

-- 对普通事实表求值（忽略谓词），用于规划模拟
function M.match(cond, records)
    if type(cond) ~= "table" then return true end
    for k, v in pairs(cond) do
        if k ~= PREDICATE and not M.matches(records[k], v) then return false end
    end
    return true
end

return M
