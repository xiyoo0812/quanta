-- util.lua
local M = {}

-- 效果哨兵：表示执行后删除该事实（置为 nil）
M.DEL = setmetatable({}, { __tostring = function() return "DEL" end })

function M.copy(t)
    if type(t) ~= "table" then return t end
    local r = {}
    for k, v in pairs(t) do r[k] = v end
    return r
end

function M.count(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

function M.keys(t)
    local r = {}
    for k in pairs(t) do r[#r + 1] = k end
    table.sort(r, function(a, b) return tostring(a) < tostring(b) end)
    return r
end

function M.signature(t)
    local parts = {}
    for _, k in ipairs(M.keys(t)) do
        parts[#parts + 1] = tostring(k) .. "=" .. tostring(t[k])
    end
    return table.concat(parts, "|")
end

return M
