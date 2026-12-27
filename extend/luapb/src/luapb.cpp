#define LUA_LIB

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
            int top = lua_gettop(L);
            lua_pushinteger(L, m_slice->size());
            //header
            pb_header* header = (pb_header*)m_slice->erase(sizeof(pb_header));
            lua_pushinteger(L, header->session_id);
            lua_pushinteger(L, header->target_id);
            lua_pushinteger(L, header->cmd_id);
            lua_pushinteger(L, header->flag);
            //cmd_id
            pb_message* msg = pbmsg_from_cmdid(header->cmd_id);
            if (msg == nullptr) {
                throw lua_exception("pb message not define cmd: {}", header->cmd_id);
            }
            try {
                decode_message(L, m_slice, msg);
            } catch (const exception& e) {
                throw lua_exception("decode pb cmdid: {} failed: {}", header->cmd_id, e.what());
            } catch (...) {
                throw lua_exception("decode pb cmdid: {} failed: unknown error", header->cmd_id);
            }
            return lua_gettop(L) - top;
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

    void pb_option(string_view otype, bool enable) {
        if (otype == "encode_default") {
            descriptor.encode_default = enable;
        }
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
