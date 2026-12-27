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
    -- 同一 repeated 字段拆成多个 packed 块, 追加而非覆盖
    local split_packed = protobuf.decode(TEST_MSG, string.char(26, 2, 1, 2, 26, 2, 3, 4))
    local sp = split_packed and split_packed.custom2 or {}
    self:report("packed split chunks", #sp == 4 and sp[1] == 1 and sp[2] == 2 and sp[3] == 3 and sp[4] == 4,
        #sp, 4)

    -- [packed = false] 显式覆盖 proto3 默认 packed: nopack = field 12, tag=(12<<3)|0=96
    local nopack_bytes = string.char(96, 1, 96, 2, 96, 3)
    local nopack_enc = protobuf.encode(TEST_MSG, { nopack = { 1, 2, 3 } })
    self:report("packed=false encode unpacked", nopack_enc == nopack_bytes, #nopack_enc, #nopack_bytes)
    local nopack_dec = protobuf.decode(TEST_MSG, nopack_bytes)
    local nopack_ok = nopack_dec.nopack and #nopack_dec.nopack == 3
        and nopack_dec.nopack[1] == 1 and nopack_dec.nopack[2] == 2 and nopack_dec.nopack[3] == 3
    self:report("packed=false decode unpacked", nopack_ok, nopack_dec.nopack and #nopack_dec.nopack, 3)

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
    -- entry 中 value(field 2, tag=18) 先于 key(field 1, tag=10) 出现
    local rev_entry = protobuf.decode(TEST_MSG, string.char(34, 6, 18, 1, 118, 10, 1, 107))
    self:report("map value before key", rev_entry and rev_entry.custom and rev_entry.custom.k == "v",
        rev_entry and rev_entry.custom and rev_entry.custom.k, "v")
    -- kvs 字段6(map<string,child_message>) entry 省略 message value: tag=50, key="m"
    local noval_entry = protobuf.decode(TEST_MSG, string.char(50, 3, 10, 1, 109))
    self:report("map omitted message value", noval_entry and noval_entry.kvs
        and type(noval_entry.kvs.m) == "table" and noval_entry.kvs.m.name == nil,
        noval_entry and noval_entry.kvs and type(noval_entry.kvs.m), "table")
    -- 连续多个空 val entry + 同一 entry 内重复空 val + 空 val 先于 key
    local multi_empty = protobuf.decode(TEST_MSG, string.char(
        34, 5, 10, 1, 97, 18, 0,       -- a = ""
        34, 5, 10, 1, 98, 18, 0,       -- b = ""
        34, 7, 10, 1, 99, 18, 0, 18, 0,-- c = "" (重复 val)
        34, 5, 18, 0, 10, 1, 100,      -- d = "" (val 先于 key)
        34, 0                          -- [""] = ""
    ))
    local mc = multi_empty and multi_empty.custom or {}
    local key_count = 0
    for k in pairs(mc) do key_count = key_count + 1 end
    self:report("map multi empty values", key_count == 5 and mc.a == "" and mc.b == ""
        and mc.c == "" and mc.d == "" and mc[""] == "", key_count, 5)
    -- wiretype 错配按 unknown field 跳过: map 字段4用 VARINT, singular 字段1用 LEN, repeated 字段3用 I32
    local wt_mismatch = protobuf.decode(TEST_MSG, string.char(32, 1, 10, 1, 120, 29, 1, 0, 0, 0, 8, 7))
    self:report("wiretype mismatch skip", wt_mismatch and wt_mismatch.id == 7
        and wt_mismatch.custom == nil and wt_mismatch.custom2 == nil,
        wt_mismatch and wt_mismatch.id, 7)
    -- 错配字段必须跳过其整个值: 32,1 后紧跟 8,7 应解出 id=7
    local wt_aligned = protobuf.decode(TEST_MSG, string.char(32, 1, 8, 7))
    self:report("wiretype mismatch value skip", wt_aligned and wt_aligned.id == 7,
        wt_aligned and wt_aligned.id, 7)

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
    --12. encode_default: 显式默认值也编码，并保持解码/再编码一致
    ------------------------------------------------------------------
    protobuf.option("encode_default", true)
    local enc_zero = protobuf.encode(NUM_MSG, { i32 = 0 })
    self:report("encode_default explicit zero", enc_zero == string.char(8, 0), #enc_zero, 2)
    local plain_d = protobuf.decode(NUM_MSG, protobuf.encode(NUM_MSG, { i32 = 5 }))
    local enc_all = protobuf.encode(NUM_MSG, plain_d)
    local enc_again = protobuf.encode(NUM_MSG, protobuf.decode(NUM_MSG, enc_all))
    self:report("encode_default fields", plain_d.i32 == 5 and plain_d.u32 == 0 and rawget(plain_d, "u32") == 0,
        sformat("%s/%s/%s", plain_d.i32, plain_d.u32, rawget(plain_d, "u32")), "5/0/0")
    self:report("encode_default consistent", enc_all == enc_again, #enc_all, #enc_again)
    protobuf.option("encode_default", false)
    local enc_none = protobuf.encode(NUM_MSG, { i32 = 5 })
    self:report("encode_default off restored", #enc_none == 2 and protobuf.encode(NUM_MSG, { i32 = 0 }) == "",
        #enc_none, 2)

    ------------------------------------------------------------------
    --13. 异常输入: 未定义消息应返回错误而不是崩溃
    ------------------------------------------------------------------
    local ok_bad = pcall(protobuf.decode, "ncmd_cs.not_exist_msg", "")
    self:report("decode unknown msg error", not ok_bad, ok_bad, false)

    ------------------------------------------------------------------
    --14. 文件级 syntax 隔离 + 无 package 声明的消息名
    ------------------------------------------------------------------
    local function pb_len_field(num, payload)
        return string.char(num * 8 + 2, #payload) .. payload
    end
    local function pb_varint(value)
        local bytes = {}
        while value >= 0x80 do
            bytes[#bytes + 1] = string.char((value % 0x80) + 0x80)
            value = math.floor(value / 0x80)
        end
        bytes[#bytes + 1] = string.char(value)
        return table.concat(bytes)
    end
    local function pb_varint_field(num, value)
        return string.char(num * 8) .. pb_varint(value)
    end
    -- FieldDescriptorProto: repeated int32 nums = 1
    local nums_field = pb_len_field(1, "nums") .. pb_varint_field(3, 1)
        .. pb_varint_field(4, 3) .. pb_varint_field(5, 5)
    -- 无 package、未声明 syntax(默认 proto2); 查询名带前导点 ".nopkg_msg"
    local pb2_file = pb_len_field(1, "test2.proto")
        .. pb_len_field(4, pb_len_field(1, "nopkg_msg") .. pb_len_field(2, nums_field))
    -- package pb3, syntax proto3
    local pb3_file = pb_len_field(1, "test3.proto")
        .. pb_len_field(2, "pb3")
        .. pb_len_field(12, "proto3")
        .. pb_len_field(4, pb_len_field(1, "pb3_msg") .. pb_len_field(2, nums_field))
    protobuf.load(pb_len_field(1, pb2_file) .. pb_len_field(1, pb3_file))
    local p2_enc = protobuf.encode(".nopkg_msg", { nums = { 1, 2 } })
    local p3_enc = protobuf.encode("pb3.pb3_msg", { nums = { 1, 2 } })
    self:report("no package message name", p2_enc == string.char(8, 1, 8, 2), #p2_enc, 4)
    self:report("proto2 unpacked default", p2_enc == string.char(8, 1, 8, 2), p2_enc, string.char(8, 1, 8, 2))
    self:report("proto3 packed default", p3_enc == string.char(10, 2, 1, 2), p3_enc, string.char(10, 2, 1, 2))

    ------------------------------------------------------------------
    --15. 热更: clear 重置 option 与 cmd 映射, 重新加载描述符与 field_refs
    ------------------------------------------------------------------
    local proto_file = environ.get("QUANTA_PROTO_FILE") or "proto/ncmd_cs.pb"
    protobuf.option("encode_default", true)
    protobuf.clear()
    protobuf.loadfile(proto_file)
    local default_reset = protobuf.encode(NUM_MSG, { i32 = 0 })
    self:report("encode_default reset after clear", default_reset == "", #default_reset, 0)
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
    --16. 负 enum 值: 10 字节符号扩展 varint 往返, 以及 descriptor 负枚举名
    ------------------------------------------------------------------
    local neg_one_bytes = string.char(104) .. string.rep("\255", 9) .. "\1"
    local neg_dec = protobuf.decode(TEST_MSG, neg_one_bytes)
    self:report("negative enum decode", neg_dec and neg_dec.neg_e == -1,
        neg_dec and neg_dec.neg_e, -1)
    local neg_enc = protobuf.encode(TEST_MSG, { neg_e = -1 })
    self:report("negative enum encode", neg_enc == neg_one_bytes, #neg_enc, #neg_one_bytes)
    local neg_min = roundtrip(TEST_MSG, { neg_e = -2147483648 })
    self:report("negative enum min", neg_min and neg_min.neg_e == -2147483648,
        neg_min and neg_min.neg_e, -2147483648)
    local neg_name = protobuf.enum("ncmd_cs.NegativeEnum", -1)
    self:report("negative enum name", neg_name == "NEG_ONE", neg_name, "NEG_ONE")

    ------------------------------------------------------------------
    --17. 编解码性能: 1000 次 num_message 往返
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
