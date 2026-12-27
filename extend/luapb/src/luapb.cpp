#define LUA_LIB

#include <cstring>

#include "luapb.h"

using namespace std;
using namespace luakit;

namespace luapb {
    thread_local luabuf                                 lpbuf;
    thread_local unordered_map<uint32_t, pb_message*>   pb_cmd_ids;
    thread_local unordered_map<string, pb_message*>     pb_cmd_names;
    thread_local unordered_map<string, uint32_t>        pb_cmd_indexs;

    #pragma pack(1)
    struct pb_header {
        union {
            uint32_t length;
            struct {
                uint32_t type : 4;  //消息类型4bit
                uint32_t flag : 5;  //flag 5bit
                uint32_t len : 23;  //23bit(8M)
            };
        };
        uint32_t    target_id;  // target_id
        uint16_t    cmd_id;     // 协议ID
        uint16_t    session_id; // sessionId
        uint8_t     crc8;       // crc8
    };
    struct grpc_header {
        uint8_t  compose;  //是否压缩
        uint32_t length;   //长度4字节(网络字节序, 上限4G)
    };
    #pragma pack()

    pb_message* pbmsg_from_cmdid(size_t cmd_id) {
        if (auto it = pb_cmd_ids.find((uint32_t)cmd_id); it != pb_cmd_ids.end()) return it->second;
        return nullptr;
    }

    pb_message* pbmsg_from_stack(lua_State* L, int index, uint16_t* cmd_id = nullptr) {
        if (lua_type(L, index) == LUA_TNUMBER) {
            auto cmdid = lua_tointeger(L, index);
            auto it = pb_cmd_ids.find((uint32_t)cmdid);
            if (it == pb_cmd_ids.end()) luaL_error(L, "invalid pb cmd: " LUA_INTEGER_FMT, cmdid);
            if (cmd_id) *cmd_id = (uint16_t)cmdid;
            return it->second;
        }
        if (lua_type(L, index) == LUA_TSTRING) {
            auto cmd_name = lua_tostring(L, index);
            auto it = pb_cmd_names.find(cmd_name);
            if (it == pb_cmd_names.end()) {
                if (cmd_id == nullptr) {
                    auto msg = find_message(cmd_name);
                    if (msg == nullptr) {
                        luaL_error(L, "invalid pb cmd_name: %s", cmd_name);
                    }
                    return msg;
                }
                luaL_error(L, "invalid pb cmd_name: %s", cmd_name);
            }
            if (cmd_id) {
                auto iit = pb_cmd_indexs.find(cmd_name);
                if (iit == pb_cmd_indexs.end()) {
                    luaL_error(L, "invalid pb cmd_name: %s", cmd_name);
                }
                *cmd_id = (uint16_t)iit->second;
            }
            return it->second;
        }
        return nullptr;
    }

    // ---------------- PB 消息表缓存池 ----------------
    // slot 内字段名与 script/feature/message.lua 的属性名保持一致
    constexpr const char* PB_F_LEN        = "len";
    constexpr const char* PB_F_SESSION_ID = "session_id";
    constexpr const char* PB_F_TARGET_ID  = "target_id";
    constexpr const char* PB_F_CMD_ID     = "cmd_id";
    constexpr const char* PB_F_FLAG       = "flag";
    constexpr const char* PB_F_REQUEST    = "request";
    constexpr const char* PB_F_RESPONSE   = "response";

    constexpr uint32_t PB_POOL_SIZE = 4;    // 首次创建的表数量
    constexpr uint32_t PB_POOL_MAX = 256;   // 单桶保护上限

    struct pb_slot {
        int ref = LUA_NOREF;
    };
    struct pb_pool {
        uint32_t key = 0;
        uint32_t gen = 0;
        vector<pb_slot> slots;
        vector<int> frees;
        uint64_t acquires = 0, releases = 0, expands = 0, overflows = 0;
    };
    struct pb_loan {
        uint32_t key = 0;
        int slot = -1;              // -1 表示 pool 满时临时建的表
        uint32_t gen = 0;
        int ref = LUA_NOREF;        // slot 表的 registry 引用
        const void* self = nullptr; // slot 表指针
        const void* req = nullptr;  // request 子表指针
        const void* res = nullptr;  // response 子表指针
    };

    thread_local unordered_map<uint32_t, pb_pool*> pb_pools;
    thread_local unordered_map<const void*, pb_loan> pb_loans;
    thread_local uint32_t pb_cache_gen = 1;
    thread_local uint32_t pb_pool_size = PB_POOL_SIZE;
    thread_local uint32_t pb_pool_max = PB_POOL_MAX;
    thread_local uint64_t pb_stat_resets = 0;

    // 清空一张表的所有一级键（hash 段 + 数组段）
    inline void pb_table_clean(lua_State* L, int idx) {
        idx = lua_absindex(L, idx);
        lua_pushnil(L);
        while (lua_next(L, idx) != 0) {
            lua_pushvalue(L, -2);
            lua_pushnil(L);
            lua_rawset(L, idx);
            lua_pop(L, 1);
        }
    }

    // 归还前清理：两个子表只清内容、保留键；元数据键全部清掉（含 session 强引用）
    inline void pb_slot_clean(lua_State* L, int idx) {
        idx = lua_absindex(L, idx);
        lua_getfield(L, idx, PB_F_REQUEST);
        if (lua_istable(L, -1)) pb_table_clean(L, -1);
        lua_pop(L, 1);
        lua_getfield(L, idx, PB_F_RESPONSE);
        if (lua_istable(L, -1)) pb_table_clean(L, -1);
        lua_pop(L, 1);
        lua_pushnil(L);
        while (lua_next(L, idx) != 0) {
            bool keep = false;
            if (lua_type(L, -2) == LUA_TSTRING) {
                auto name = lua_tostring(L, -2);
                keep = (std::strcmp(name, PB_F_REQUEST) == 0 || std::strcmp(name, PB_F_RESPONSE) == 0);
            }
            if (!keep) {
                lua_pushvalue(L, -2);
                lua_pushnil(L);
                lua_rawset(L, idx);
            }
            lua_pop(L, 1);
        }
    }

    inline int pb_slot_create(lua_State* L, pb_message* msg) {
        int n = msg ? (int)msg->fields.size() : 8;
        lua_createtable(L, 0, 12);
        lua_createtable(L, 0, n);
        lua_setfield(L, -2, PB_F_REQUEST);
        lua_createtable(L, 0, n);
        lua_setfield(L, -2, PB_F_RESPONSE);
        return luaL_ref(L, LUA_REGISTRYINDEX);
    }

    inline void pb_pool_expand(lua_State* L, pb_pool* pool, pb_message* msg) {
        size_t cur = pool->slots.size();
        size_t add = cur == 0 ? pb_pool_size : cur;   // 首建 pool_size，之后每次翻倍
        if (cur + add > pb_pool_max) {
            add = pb_pool_max > cur ? pb_pool_max - cur : 0;
        }
        if (add == 0) return;                          // 到上限，由 acquire 走溢出分支
        for (size_t i = 0; i < add; ++i) {
            int ref = pb_slot_create(L, msg);
            pool->frees.push_back((int)pool->slots.size());
            pool->slots.push_back({ ref });
        }
        if (cur > 0) pool->expands++;
    }

    inline pb_pool* pb_pool_get(lua_State* L, uint32_t key, pb_message* msg) {
        if (auto it = pb_pools.find(key); it != pb_pools.end()) return it->second;
        auto* pool = new pb_pool();
        pool->key = key;
        pool->gen = pb_cache_gen;
        pb_pools.emplace(key, pool);
        pb_pool_expand(L, pool, msg);                  // 首次用到该 cmd 才创建缓存表
        return pool;
    }

    // 借出一个 slot 并压到栈顶；slot/request/response 三个指针都映射到同一 loan
    inline void pb_cache_acquire(lua_State* L, uint32_t key, pb_message* msg) {
        auto* pool = pb_pool_get(L, key, msg);
        if (pool->frees.empty()) pb_pool_expand(L, pool, msg);
        pb_loan loan;
        loan.key = key;
        loan.gen = pool->gen;
        if (!pool->frees.empty()) {
            loan.slot = pool->frees.back();
            pool->frees.pop_back();
            loan.ref = pool->slots[loan.slot].ref;
            lua_rawgeti(L, LUA_REGISTRYINDEX, loan.ref);
        } else {
            loan.slot = -1;                            // 溢出：临时表，release 时直接丢弃
            loan.ref = pb_slot_create(L, msg);
            lua_rawgeti(L, LUA_REGISTRYINDEX, loan.ref);
            pool->overflows++;
        }
        int idx = lua_gettop(L);
        loan.self = lua_topointer(L, idx);
        lua_getfield(L, idx, PB_F_REQUEST);
        loan.req = lua_topointer(L, -1);
        lua_pop(L, 1);
        lua_getfield(L, idx, PB_F_RESPONSE);
        loan.res = lua_topointer(L, -1);
        lua_pop(L, 1);
        pb_loans[loan.self] = loan;
        pb_loans[loan.req] = loan;
        pb_loans[loan.res] = loan;
        pool->acquires++;
    }

    // release 允许传 slot 表、request 或 response 子表；非池表为 no-op
    inline void pb_cache_release(lua_State* L, int index) {
        int idx = lua_absindex(L, index);
        if (!lua_istable(L, idx)) return;
        auto it = pb_loans.find(lua_topointer(L, idx));
        if (it == pb_loans.end()) return;
        pb_loan loan = it->second;
        pb_loans.erase(loan.self);
        pb_loans.erase(loan.req);
        pb_loans.erase(loan.res);
        lua_rawgeti(L, LUA_REGISTRYINDEX, loan.ref);
        pb_slot_clean(L, -1);
        lua_pop(L, 1);
        auto pit = pb_pools.find(loan.key);
        if (pit != pb_pools.end() && pit->second->gen == loan.gen && loan.slot >= 0) {
            pit->second->frees.push_back(loan.slot);
            pit->second->releases++;
            return;
        }
        // 溢出表，或 reset 之后归还的在途旧表：释放引用，交给 GC
        luaL_unref(L, LUA_REGISTRYINDEX, loan.ref);
    }

    void pb_cache_reset(lua_State* L) {
        unordered_set<int> in_use;
        for (auto& [_, loan] : pb_loans) in_use.insert(loan.ref);
        for (auto& [_, pool] : pb_pools) {
            for (auto& slot : pool->slots) {
                if (in_use.count(slot.ref)) continue;  // 在途表交由 release 释放
                luaL_unref(L, LUA_REGISTRYINDEX, slot.ref);
            }
            delete pool;
        }
        pb_pools.clear();
        pb_cache_gen++;                                 // 在途旧表归还时 gen 不匹配，不会污染新池
        pb_stat_resets++;
    }

    inline size_t pb_decode_failed(lua_State* L, int base, int slot_idx, uint32_t key, const char* what) {
        string err = "decode pb cmdid: " + std::to_string(key) + " failed: " + what;
        lua_settop(L, slot_idx);                        // 丢掉 decode 残留，保留 slot
        pb_cache_release(L, slot_idx);
        lua_settop(L, base);
        lua_pushnil(L);
        lua_pushlstring(L, err.data(), err.size());
        return 2;
    }

    class pbcodec : public codec_base {
    public:
        virtual int load_packet() {
            if (!m_slice) return 0;
            pb_header* header =(pb_header*)m_slice->peek(sizeof(pb_header));
            if (!header) return 0;
            uint32_t len = header->len;
            if (len < sizeof(pb_header)) return -1;
            if (!m_slice->peek(len)) return 0;
            m_packet_len = len;
            return m_packet_len;
        }

        virtual uint8_t* encode(lua_State* L, int index, size_t* len) {
            //header
            pb_header header{};
            //session_id
            header.session_id = (lua_tointeger(L, index++) & 0xffff);
            //cmdid
            pb_message* msg = pbmsg_from_stack(L, index++, &header.cmd_id);
            if (msg == nullptr) luaL_error(L, "invalid pb cmd type");
            //other
            header.flag = (uint8_t)lua_tointeger(L, index++);
            header.type = (uint8_t)lua_tointeger(L, index++);
            header.target_id = (uint32_t)lua_tointeger(L, index++);
            //encode
            m_buf->clean();
            m_buf->hold_place(sizeof(pb_header));
            try {
                encode_message(L, index, m_buf, msg);
            } catch (const exception& e) {
                luaL_error(L, "%s", e.what());
            }
            if (m_buf->size() > 0x7FFFFF) {
                luaL_error(L, "pb packet too large: %zu", m_buf->size());
            }
            *len = m_buf->size();
            header.len = *len;
            m_buf->copy(0, (uint8_t*)&header, sizeof(pb_header));
            return m_buf->head();
        }

        virtual size_t decode(lua_State* L) {
            // 成功返回 (msg, nil)，失败返回 (nil, err)，err 交给 Lua 侧输出日志
            size_t recv_len = m_slice->size();
            //header
            pb_header* header = (pb_header*)m_slice->erase(sizeof(pb_header));
            uint32_t key = header->cmd_id;
            pb_message* msg = pbmsg_from_cmdid(key);
            if (msg == nullptr) {
                string err = "pb message not define cmd: " + std::to_string(key);
                lua_pushnil(L);
                lua_pushlstring(L, err.data(), err.size());
                return 2;
            }
            int base = lua_gettop(L);
            pb_cache_acquire(L, key, msg);              // slot 压栈
            int slot_idx = lua_gettop(L);
            // header 字段直接写进 msg，Lua 侧不再需要一堆标量返回值
            lua_pushinteger(L, (lua_Integer)recv_len);  lua_setfield(L, slot_idx, PB_F_LEN);
            lua_pushinteger(L, header->session_id);     lua_setfield(L, slot_idx, PB_F_SESSION_ID);
            lua_pushinteger(L, header->target_id);      lua_setfield(L, slot_idx, PB_F_TARGET_ID);
            lua_pushinteger(L, key);                    lua_setfield(L, slot_idx, PB_F_CMD_ID);
            lua_pushinteger(L, header->flag);           lua_setfield(L, slot_idx, PB_F_FLAG);
            lua_getfield(L, slot_idx, PB_F_REQUEST);    // decode 目标：request 子表
            try {
                decode_message(L, m_slice, msg);
            } catch (const exception& e) {
                throw lua_exception("decode pb cmdid: {} failed: {}", header->cmd_id, e.what());
            } catch (...) {
                throw lua_exception("decode pb cmdid: {} failed: unknown error", header->cmd_id);
            }
            lua_pop(L, 1);                              // 弹出 request，slot 留在栈顶作为 msg
            lua_pushnil(L);                             // err = nil
            return 2;
        }
    };

    class grpccodec : public codec_base {
    public:
        virtual int load_packet() {
            if (!m_slice) return 0;
            grpc_header* header = (grpc_header*)m_slice->peek(sizeof(grpc_header));
            if (!header) return 0;
            uint32_t len = byteswap(header->length);
            if (!m_slice->peek(len, sizeof(grpc_header))) return 0;
            m_packet_len = len + sizeof(grpc_header);
            return m_packet_len;
        }

        virtual uint8_t* encode(lua_State* L, int index, size_t* len) {
            m_buf->clean();
            m_buf->hold_place(sizeof(grpc_header));
            //input_type
            auto input_type = lua_tostring(L, index + 1);
            if (!input_type) luaL_error(L, "invalid input_type");
            pb_message* msg = find_message(input_type);
            if (!msg) luaL_error(L, "invalid input_type: %s", input_type);
            try {
                encode_message(L, index, m_buf, msg);
            } catch (const exception& e) {
                luaL_error(L, "%s", e.what());
            }
            //header
            grpc_header header{};
            uint32_t size = (uint32_t)(m_buf->size() - sizeof(grpc_header));
            header.length = byteswap(size);
            header.compose = 0;
            m_buf->copy(0, (uint8_t*)&header, sizeof(grpc_header));
            return m_buf->data(len);
        }

        virtual size_t decode(lua_State* L) {
            //output_type
            auto output_type = lua_tostring(L, -1);
            if (!output_type) throw lua_exception("output_type missing");
            lua_pop(L, 1);
            //header
            int top = lua_gettop(L);
            grpc_header* header = (grpc_header*)m_slice->erase(sizeof(grpc_header));
            if (!header) throw lua_exception("grpc_header buffer not enough");
            //msg
            pb_message* msg = find_message(output_type);
            if (!msg) throw lua_exception("output_type : {} not define", output_type);
            try {
                decode_message(L, m_slice, msg);
            } catch (const exception& e) {
                throw lua_exception("output_type: {} decode failed: {}", output_type, e.what());
            } catch (...) {
                throw lua_exception("output_type: {} decode failed: unknown error", output_type);
            }
            return lua_gettop(L) - top;
        }
    };

    inline codec_base* pb_codec() {
        pbcodec* codec = new pbcodec();
        codec->set_buff(&lpbuf);
        return codec;
    }

    inline codec_base* grpc_codec() {
        grpccodec* codec = new grpccodec();
        codec->set_buff(&lpbuf);
        return codec;
    }

    int load_pb(lua_State* L) {
        size_t len;
        auto data = luaL_checklstring(L, 1, &len);
        auto dslice = slice((uint8_t*)data, len);
        read_file_descriptor_set(L, &dslice);
        lua_pushboolean(L, 1);
        return 1;
    }

    int load_file(lua_State* L, const char* filename) {
        std::error_code ec;
        size_t len = filesystem::file_size(filename, ec);
        if (ec) return 0;
        FILE* fp = fopen(filename, "rb");
        if (!fp) return 0;
        vector<uint8_t> data(len);
        size_t read_len = fread(data.data(), 1, len, fp);
        fclose(fp);
        if (read_len != len) return 0;
        auto fslice = slice(data.data(), len);
        read_file_descriptor_set(L, &fslice);
        lua_pushboolean(L, 1);
        return 1;
    }

    int pb_encode(lua_State* L) {
        auto cmd_name = luaL_checkstring(L, 1);
        auto msg = find_message(cmd_name);
        if (msg == nullptr) return luaL_error(L, "invalid pb cmd type: %s", cmd_name);
        luaL_checktype(L, 2, LUA_TTABLE);
        lpbuf.clean();
        try {
            encode_message(L, 2, &lpbuf, msg);
        } catch (const exception& e){
            return luaL_error(L, "%s", e.what());
        }
        push_string(L, (char*)lpbuf.head(), lpbuf.size(), 3, nullptr, nullptr);
        return 1;
    }

    int pb_decode(lua_State* L) {
        size_t len;
        auto cmd_name = luaL_checkstring(L, 1);
        auto msg = find_message(cmd_name);
        if (msg == nullptr) return luaL_error(L, "invalid pb cmd type: %s", cmd_name);
        auto val = (const uint8_t*)luaL_checklstring(L, 2, &len);
        slice s = slice((uint8_t*)val, len);
        try {
            decode_message(L, &s, msg);
        } catch (const exception& e) {
            return luaL_error(L, "%s", e.what());
        }
        return 1;
    }

    int pb_enum_id(lua_State* L) {
        auto efullname = lua_tostring(L, 1);
        if (auto penum = find_enum(efullname); penum) {
            if (lua_type(L, 2) == LUA_TSTRING) {
                auto key = lua_tostring(L, 2);
                auto it = penum->kvpair.find(key);
                if (it != penum->kvpair.end()) {
                    lua_pushinteger(L, it->second);
                    return 1;
                }
            }
            if (lua_type(L, 2) == LUA_TNUMBER) {
                int32_t key = lua_tointeger(L, 2);
                auto it = penum->vkpair.find(key);
                if (it != penum->vkpair.end()) {
                    lua_pushlstring(L, it->second.data(), it->second.size());
                    return 1;
                }
            }
        }
        return 0;
    }

    // option 兼容旧的 (name, bool)，另外支持 (pool_size|pool_max, number)
    int pb_option(lua_State* L) {
        auto otype = lua_tostring(L, 1);
        if (!otype) return 0;
        string_view o(otype);
        if (o == "pool_size") {
            uint32_t v = (uint32_t)lua_tointeger(L, 2);
            pb_pool_size = v > 0 ? v : PB_POOL_SIZE;
            return 0;
        }
        if (o == "pool_max") {
            uint32_t v = (uint32_t)lua_tointeger(L, 2);
            pb_pool_max = v > pb_pool_size ? v : pb_pool_size;
            return 0;
        }
        bool enable = lua_toboolean(L, 2);
        if (o == "encode_default") {
            descriptor.encode_default = enable;
        }
        return 0;
    }

    // 业务/框架借表：返回 slot 的 request 子表，调用方当普通 PB 表赋值即可
    int pb_acquire(lua_State* L) {
        uint32_t key = (uint32_t)lua_tointeger(L, 1);
        pb_message* msg = pbmsg_from_cmdid(key);
        if (msg == nullptr) luaL_error(L, "invalid pb cmd: %u", key);
        pb_cache_acquire(L, key, msg);
        lua_getfield(L, -1, PB_F_REQUEST);
        return 1;
    }

    // 框架内部归还：传 slot / request / response 均可，非池表 no-op
    int pb_release(lua_State* L) {
        pb_cache_release(L, 2);
        return 0;
    }

    int pb_reset_cache(lua_State* L) {
        pb_cache_reset(L);
        return 0;
    }

    int pb_cache_stat(lua_State* L) {
        uint64_t acquires = 0, releases = 0, expands = 0, overflows = 0;
        size_t slots = 0;
        for (auto& [_, pool] : pb_pools) {
            acquires += pool->acquires;
            releases += pool->releases;
            expands += pool->expands;
            overflows += pool->overflows;
            slots += pool->slots.size();
        }
        lua_createtable(L, 0, 12);
        auto seti = [L](const char* name, uint64_t value) {
            lua_pushinteger(L, (lua_Integer)value);
            lua_setfield(L, -2, name);
        };
        seti("pool_size", pb_pool_size);
        seti("pool_max", pb_pool_max);
        seti("gen", pb_cache_gen);
        seti("resets", pb_stat_resets);
        seti("pools", pb_pools.size());
        seti("slots", slots);
        seti("in_use", pb_loans.size() / 3);
        seti("acquires", acquires);
        seti("releases", releases);
        seti("expands", expands);
        seti("overflows", overflows);
        return 1;
    }

    
    int pb_clear(lua_State* L) {
        for (auto& [_, ref] : descriptor.field_refs) {
            luaL_unref(L, LUA_REGISTRYINDEX, ref);
        }
        pb_cmd_ids.clear();
        pb_cmd_names.clear();
        pb_cmd_indexs.clear();
        descriptor.clean();
        return 0;
    }

    int open_luapb(lua_State* L) {
        kit_state kit_state(L);
        lua_table luapb = kit_state.new_table();
        luapb.set_function("load", load_pb);
        luapb.set_function("enum", pb_enum_id);
        luapb.set_function("enums", pb_enums);
        luapb.set_function("clear", pb_clear);
        luapb.set_function("decode", pb_decode);
        luapb.set_function("encode", pb_encode);
        luapb.set_function("pbcodec", pb_codec);
        luapb.set_function("fields", pb_fields);
        luapb.set_function("option", pb_option);
        luapb.set_function("acquire", pb_acquire);
        luapb.set_function("release", pb_release);
        luapb.set_function("reset_cache", pb_reset_cache);
        luapb.set_function("cache_stat", pb_cache_stat);
        luapb.set_function("loadfile", load_file);
        luapb.set_function("messages", pb_messages);
        luapb.set_function("services", pb_services);
        luapb.set_function("grpccodec", grpc_codec);
        luapb.set_function("bind_cmd", [](uint32_t cmd_id, std::string name, std::string fullname) {
            if (auto message = find_message(fullname.c_str()); message) {
                pb_cmd_names[name] = message;
                pb_cmd_ids[cmd_id] = message;
                pb_cmd_indexs[name] = cmd_id;
            }
        });
        return kit_state.register_lib("protobuf", luapb);
    }
}

extern "C" {
    LUALIB_API int luaopen_luapb(lua_State* L) {
        return luapb::open_luapb(L);
    }
}
