-- luadb_test.lua
local sformat       = string.format
local luadb         = require("luadb")

local TestCase      = import("test/case.lua")
local LuadbTest     = class(TestCase)

function LuadbTest:run()
    ------------------------------------------------------------------
    --1. 导出接口与枚举
    ------------------------------------------------------------------
    local T = luadb.BSON_TYPE
    self:report("bson enum document", T.BSON_DOCUMENT == 3, T.BSON_DOCUMENT, 3)
    self:report("bson enum int64", T.BSON_INT64 == 18, T.BSON_INT64, 18)
    self:report("pgsql enums", luadb.pgsql_type_f.QUERY ~= nil and luadb.auth_type_t.MD5 ~= nil,
        "exists", "exists")
    self:report("codec factories", type(luadb.mongocodec) == "function"
        and type(luadb.mysqlcodec) == "function"
        and type(luadb.pgsqlcodec) == "function"
        and type(luadb.rediscodec) == "function", "functions", "functions")

    ------------------------------------------------------------------
    --2. BSON 基础类型 encode/decode 往返
    ------------------------------------------------------------------
    local src = {
        name = "quanta",
        count = 42,
        ratio = 1.5,
        ok = true,
        nested = { a = 1, b = "x" },
        arr = { 10, 20, 30 },
    }
    local bin = luadb.encode(src)
    self:report("encode returns bytes", type(bin) == "string" and #bin > 0,
        sformat("%s/%d", type(bin), #bin), "string>0")
    local back = luadb.decode(bin)
    self:report("decode string", back.name == "quanta", back.name, "quanta")
    self:report("decode number", back.count == 42, back.count, 42)
    self:report("decode real", back.ratio == 1.5, back.ratio, 1.5)
    self:report("decode boolean", back.ok == true, back.ok, true)
    self:report("decode nested", type(back.nested) == "table" and back.nested.a == 1 and back.nested.b == "x",
        back.nested, "{a=1,b=x}")
    self:report("decode array", type(back.arr) == "table" and back.arr[1] == 10 and back.arr[3] == 30,
        back.arr, "{10,20,30}")

    ------------------------------------------------------------------
    --3. BSON 特殊类型(ObjectId / Date / Int64 / Binary / Regex)
    ------------------------------------------------------------------
    local raw = luadb.encode({
        oid = luadb.objectid("0123456789abcdef01234567"),
        expire = luadb.date(1700000000),
        big = luadb.int64(9223372036854775807),
        bin = luadb.binary("abc"),
        rx = luadb.regex("^ab", "i"),
    })
    back = luadb.decode(raw)
    self:report("objectid roundtrip", back.oid == "0123456789abcdef01234567", back.oid, "24 hex")
    self:report("date roundtrip", back.expire == 1700000000000, back.expire, 1700000000000)
    self:report("int64 roundtrip", back.big == 9223372036854775807, back.big, 9223372036854775807)
    self:report("binary roundtrip", type(back.bin) == "table" and back.bin.binary == "abc" and back.bin.subtype == 0,
        back.bin, "{binary=abc,subtype=0}")
    self:report("regex roundtrip", type(back.rx) == "table" and back.rx.pattern == "^ab" and back.rx.option == "i",
        back.rx, "{pattern=^ab,option=i}")
end

return LuadbTest
