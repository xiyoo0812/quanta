-- protobuf_test.lua

local sformat       = string.format
local log_info      = logger.info

local TestCase      = import("test/case.lua")
local ProtoTest     = class(TestCase)

local NUM_MSG       = "ncmd_cs.num_message"
local TEST_MSG      = "ncmd_cs.test_message"
local ENUM_NAME     = "ncmd_cs.BtNodeId"

-- luapb 用 Lua number 承载数值; 超过 2^53 会丢精度, 故极值取 2^53-1 以内
local intmin = {
    i32 = -2147483648, s32 = -2147483648, sf32 = -2147483648,
    i64 = -9007199254740991, s64 = -9007199254740991, sf64 = -9007199254740991,
    u32 = 0, u64 = 0, f32 = 0, f64 = 0, d32 = 0, d64 = 0,
}
local intnor = {
    i32 = -60, s32 = -666, u32 = 98656, f32 = 9865688, sf32 = -6665,
    i64 = -554545, sf64 = 6568454, u64 = 98456445645, s64 = 645645,
    f64 = 88654465465, d32 = 3.141592, d64 = 3.1415926535,
}
local intmax = {
    i32 = 2147483647, s32 = 2147483647, sf32 = 2147483647,
    u32 = 4294967295, f32 = 4294967295,
    i64 = 9007199254740991, s64 = 9007199254740991, sf64 = 9007199254740991,
    u64 = 9007199254740991, f64 = 9007199254740991,
    d32 = 3.402823466e38, d64 = 1.7976931348623157e308,
}

local function roundtrip(msg, data)
    local bytes = protobuf.encode(msg, data)
    if not bytes then return nil end
    return protobuf.decode(msg, bytes)
end

local function check_fields(self, title, src, dst)
    for k, v in pairs(src) do
        local actual = dst and dst[k]
        --float32(d32) 有精度损失, 用相对误差比较; 其余类型精确比较
        local ok = k == "d32" and actual ~= nil and math.abs(actual - v) <= math.abs(v) * 1e-6
            or actual == v
        self:report(sformat("%s.%s", title, k), ok, actual, v)
    end
end

function ProtoTest:run()
    ------------------------------------------------------------------
    --1. 枚举: 名称 <-> id 双向映射
    ------------------------------------------------------------------
    local login_id = protobuf.enum(ENUM_NAME, "BT_LOGIN")
    self:report("enum name->id", login_id == 1001, login_id, 1001)
    local login_name = protobuf.enum(ENUM_NAME, 1001)
    self:report("enum id->name", login_name == "BT_LOGIN", login_name, "BT_LOGIN")

    ------------------------------------------------------------------
    --2. num_message: 最小值往返
    ------------------------------------------------------------------
    self:report("min encode non-empty", #protobuf.encode(NUM_MSG, intmin) > 0, true, true)
    local min_data = roundtrip(NUM_MSG, intmin)
    check_fields(self, "min", intmin, min_data)

    ------------------------------------------------------------------
    --3. num_message: 常规值往返
    ------------------------------------------------------------------
    local nor_data = roundtrip(NUM_MSG, intnor)
    check_fields(self, "nor", intnor, nor_data)

    ------------------------------------------------------------------
    --4. num_message: 最大值往返
    ------------------------------------------------------------------
    local max_data = roundtrip(NUM_MSG, intmax)
    check_fields(self, "max", intmax, max_data)

    ------------------------------------------------------------------
    --5. 缺失字段取零值(proto3 语义)
    ------------------------------------------------------------------
    local partial = roundtrip(NUM_MSG, { i32 = 5 })
    self:report("default i32", partial.i32 == 5, partial.i32, 5)
    self:report("default u32 zero", partial.u32 == 0, partial.u32, 0)
    self:report("default i64 zero", partial.i64 == 0, partial.i64, 0)
    self:report("default d32 zero", partial.d32 == 0, partial.d32, 0)

    ------------------------------------------------------------------
    --6. 编码确定性: 相同数据两次编码结果一致
    ------------------------------------------------------------------
    local e1 = protobuf.encode(NUM_MSG, intnor)
    local e2 = protobuf.encode(NUM_MSG, intnor)
    self:report("encode deterministic", e1 == e2, #e1, #e2)

    ------------------------------------------------------------------
    --7. test_message: 标量 + 嵌套 child + map + repeated + map<message>
    ------------------------------------------------------------------
    local data = {
        id = 1001014162,
        child = { id = 1, name = "hot", values = { one = "xiluo", two = "wergins" } },
        childs = {
            { id = 2, name = "laker", values = { one = "doncici", two = "james" } },
            { id = 3, name = "gsa",   values = { one = "curry",  two = "green" } },
        },
        kvs = {
            king   = { id = 4, name = "king",   values = { one = "drozan", two = "foxs" } },
            capper = { id = 5, name = "capper", values = { one = "harden", two = "lenarde" } },
        },
        custom = { role_id = "107216333761938434", name = "aaa", gender = "2", model = "3" },
        custom2 = { 1, 2, 3, 888, 666 },
    }
    local tdata = roundtrip(TEST_MSG, data)
    self:report("test_message id", tdata and tdata.id == data.id, tdata and tdata.id, data.id)
    self:report("nested child.name", tdata and tdata.child and tdata.child.name == "hot",
        tdata and tdata.child and tdata.child.name, "hot")
    self:report("nested child.map", tdata and tdata.child and tdata.child.values
        and tdata.child.values.one == "xiluo", tdata and tdata.child and tdata.child.values and tdata.child.values.one, "xiluo")
    self:report("repeated custom2 len", tdata and type(tdata.custom2) == "table" and #tdata.custom2 == 5,
        tdata and tdata.custom2 and #tdata.custom2, 5)
    local c2 = tdata and tdata.custom2 or {}
    self:report("repeated custom2[4]", c2[4] == 888, c2[4], 888)
    self:report("map custom.gender", tdata and tdata.custom and tdata.custom.gender == "2",
        tdata and tdata.custom and tdata.custom.gender, "2")
    self:report("repeated childs len", tdata and tdata.childs and #tdata.childs == 2,
        tdata and tdata.childs and #tdata.childs, 2)
    local ch2 = tdata and tdata.childs and tdata.childs[2]
    self:report("repeated childs[2].name", ch2 and ch2.name == "gsa", ch2 and ch2.name, "gsa")
    self:report("map<string,msg> kvs.king", tdata and tdata.kvs and tdata.kvs.king
        and tdata.kvs.king.name == "king", tdata and tdata.kvs and tdata.kvs.king and tdata.kvs.king.name, "king")

    ------------------------------------------------------------------
    --8. packed/unpacked repeated: 标准 wire 格式互通
    ------------------------------------------------------------------
    -- custom2 = repeated int32 field 3, packed 标准编码: tag=(3<<3)|2=26, len=3, [1,2,3]
    local packed_bytes = string.char(26, 3, 1, 2, 3)
    local packed_dec = protobuf.decode(TEST_MSG, packed_bytes)
    local packed_dec_ok = packed_dec.custom2 and #packed_dec.custom2 == 3
        and packed_dec.custom2[1] == 1 and packed_dec.custom2[2] == 2 and packed_dec.custom2[3] == 3
    self:report("packed decode standard", packed_dec_ok, packed_dec.custom2 and #packed_dec.custom2, 3)
    local packed_enc = protobuf.encode(TEST_MSG, { custom2 = { 1, 2, 3 } })
    self:report("packed encode standard", packed_enc == packed_bytes, #packed_enc, #packed_bytes)
    -- unpacked 编码: 每元素 tag=(3<<3)|0=24, 解码侧需要兼容
    local unpacked_bytes = string.char(24, 1, 24, 2, 24, 3)
    local unpacked_dec = protobuf.decode(TEST_MSG, unpacked_bytes)
    local unpacked_ok = unpacked_dec.custom2 and #unpacked_dec.custom2 == 3
        and unpacked_dec.custom2[1] == 1 and unpacked_dec.custom2[2] == 2 and unpacked_dec.custom2[3] == 3
    self:report("unpacked decode compatible", unpacked_ok, unpacked_dec.custom2 and #unpacked_dec.custom2, 3)

    ------------------------------------------------------------------
    --9. repeated 默认值/空串必须保留
    ------------------------------------------------------------------
    local rep_zero = roundtrip(TEST_MSG, { custom2 = { 0, 1, 0, 3 } })
    local rep0 = rep_zero and rep_zero.custom2 or {}
    self:report("repeated int32 keep zero len", #rep0 == 4, #rep0, 4)
    self:report("repeated int32 keep zero values", rep0[1] == 0 and rep0[2] == 1 and rep0[3] == 0 and rep0[4] == 3,
        rep0[1] and rep0[4], "0,1,0,3")
    local rep_str = roundtrip(TEST_MSG, { tags = { "", "a", "" } })
    local rtags = rep_str and rep_str.tags or {}
    self:report("repeated string keep empty", #rtags == 3 and rtags[1] == "" and rtags[2] == "a" and rtags[3] == "",
        #rtags, 3)
    -- 超过 0x4000/64K 的大 packed 数组: 覆盖多字节长度前缀与缓冲扩容
    local large = {}
    for i = 1, 25000 do large[i] = (i % 2 == 0) and 0 or 100000 end
    local large_d = roundtrip(TEST_MSG, { custom2 = large })
    self:report("packed large repeated len", large_d and large_d.custom2 and #large_d.custom2 == 25000,
        large_d and large_d.custom2 and #large_d.custom2, 25000)
    self:report("packed large repeated values", large_d and large_d.custom2
        and large_d.custom2[1] == 100000 and large_d.custom2[2] == 0 and large_d.custom2[25000] == 0,
        large_d and large_d.custom2 and large_d.custom2[1], 100000)

    ------------------------------------------------------------------
    --10. map 默认 key/value 往返与标准空 entry 解码
    ------------------------------------------------------------------
    local map_def = roundtrip(TEST_MSG, { custom = { a = "", b = "x" } })
    self:report("map string empty value", map_def and map_def.custom and map_def.custom.a ~= nil and map_def.custom.a == ""
        and map_def.custom.b == "x", map_def and map_def.custom and map_def.custom.a, "")
    local idmap_def = roundtrip(TEST_MSG, { idmap = { [0] = "", [5] = "five" } })
    self:report("map int zero key", idmap_def and idmap_def.idmap and idmap_def.idmap[0] ~= nil
        and idmap_def.idmap[0] == "" and idmap_def.idmap[5] == "five", idmap_def and idmap_def.idmap and idmap_def.idmap[0], "")
    -- custom 字段4(map<string,string>) 的标准空 entry: tag=34, entry len=0
    local empty_entry = protobuf.decode(TEST_MSG, string.char(34, 0))
    self:report("map empty entry decode", empty_entry and empty_entry.custom and empty_entry.custom[""] ~= nil
        and empty_entry.custom[""] == "", empty_entry and empty_entry.custom and empty_entry.custom[""], "")

    ------------------------------------------------------------------
    --11. oneof: 成员名称为键、默认值 presence、未激活为 nil
    ------------------------------------------------------------------
    local o_str = roundtrip(TEST_MSG, { str = "hello" })
    self:report("oneof str roundtrip", o_str and o_str.str == "hello" and o_str.num == nil,
        o_str and tostring(o_str.str) .. "/" .. tostring(o_str.num), "hello/nil")
    local o_zero_bytes = protobuf.encode(TEST_MSG, { num = 0 })
    self:report("oneof default value encode", o_zero_bytes == string.char(72, 0), #o_zero_bytes, 2)
    local o_zero = o_zero_bytes and protobuf.decode(TEST_MSG, o_zero_bytes)
    self:report("oneof default value decode", o_zero and o_zero.num == 0 and o_zero.str == nil,
        o_zero and tostring(o_zero.num) .. "/" .. tostring(o_zero.str), "0/nil")
    local o_empty = protobuf.decode(TEST_MSG, "")
    self:report("oneof absent nil", o_empty and o_empty.str == nil and o_empty.num == nil,
        o_empty and tostring(o_empty.str) .. "/" .. tostring(o_empty.num), "nil/nil")

    ------------------------------------------------------------------
    --12. 元表默认值: option 在 load 之后开启、缺失默认值、pairs/rawget
    ------------------------------------------------------------------
    protobuf.option("use_mteatable", true)
    local meta_d = protobuf.decode(NUM_MSG, protobuf.encode(NUM_MSG, { i32 = 5 }))
    self:report("metatable default", meta_d.i32 == 5 and meta_d.u32 == 0 and meta_d.d32 == 0,
        sformat("%s/%s/%s", meta_d.i32, meta_d.u32, meta_d.d32), "5/0/0")
    self:report("metatable rawget nil", rawget(meta_d, "u32") == nil, rawget(meta_d, "u32"), nil)
    local meta_seen = 0
    for _ in pairs(meta_d) do meta_seen = meta_seen + 1 end
    self:report("metatable pairs only present", meta_seen == 1, meta_seen, 1)
    local meta_tm = protobuf.decode(TEST_MSG, protobuf.encode(TEST_MSG, { id = 7 }))
    self:report("metatable complex nil", meta_tm.child == nil and meta_tm.custom2 == nil,
        sformat("%s/%s", meta_tm.child, meta_tm.custom2), "nil/nil")
    self:report("metatable oneof nil", meta_tm.str == nil and meta_tm.num == nil,
        sformat("%s/%s", meta_tm.str, meta_tm.num), "nil/nil")

    -- encode_default 在元表/非元表解码表上应产出一致字节
    protobuf.option("encode_default", true)
    local enc_meta = protobuf.encode(NUM_MSG, meta_d)
    protobuf.option("use_mteatable", false)
    local plain_d = protobuf.decode(NUM_MSG, protobuf.encode(NUM_MSG, { i32 = 5 }))
    local enc_plain = protobuf.encode(NUM_MSG, plain_d)
    self:report("encode_default consistent", enc_meta == enc_plain, #enc_meta, #enc_plain)
    protobuf.option("encode_default", false)
    self:report("metatable off restored", plain_d.u32 == 0 and rawget(plain_d, "u32") == 0,
        rawget(plain_d, "u32"), 0)

    ------------------------------------------------------------------
    --13. 异常输入: 未定义消息应返回错误而不是崩溃
    ------------------------------------------------------------------
    local ok_bad = pcall(protobuf.decode, "ncmd_cs.not_exist_msg", "")
    self:report("decode unknown msg error", not ok_bad, ok_bad, false)

    ------------------------------------------------------------------
    --14. 热更: clear 后重新加载描述符与 cmd 映射, field_refs 不应悬垂
    ------------------------------------------------------------------
    local proto_file = environ.get("QUANTA_PROTO_FILE") or "proto/ncmd_cs.pb"
    protobuf.clear()
    protobuf.loadfile(proto_file)
    local reloaded = roundtrip(NUM_MSG, intnor)
    self:report("reload after clear", reloaded and reloaded.i32 == intnor.i32 and reloaded.s64 == intnor.s64,
        reloaded and reloaded.i32, intnor.i32)
    -- 恢复 cmd 绑定，保持与 protobuf_mgr.define_command 一致
    local function ends_with(s, suffix)
        return #s >= #suffix and s:sub(-#suffix) == suffix
    end
    for full_name, proto_name in pairs(protobuf.messages()) do
        if ends_with(proto_name, "_req") or ends_with(proto_name, "_res") or ends_with(proto_name, "_ntf") then
            local msg_name = "NID_" .. string.upper(proto_name)
            local msg_id = protobuf.enum("ncmd_cs.NCmdId", msg_name)
            if msg_id then
                protobuf.bind_cmd(msg_id, msg_name, full_name)
            end
        end
    end

    ------------------------------------------------------------------
    --15. 编解码性能: 1000 次 num_message 往返
    ------------------------------------------------------------------
    local t1 = timer.time()
    for _ = 1, 1000 do
        local bytes = protobuf.encode(NUM_MSG, intnor)
        protobuf.decode(NUM_MSG, bytes)
    end
    local cost = timer.time() - t1
    self:report("protobuf perf 1000", cost >= 0, cost, ">=0")
    log_info("[protobuf perf] 1000 x (encode+decode): {} ms", cost)
end

return ProtoTest
