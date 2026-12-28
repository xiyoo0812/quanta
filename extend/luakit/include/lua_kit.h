#pragma once

#include "lua_buff.h"
#include "lua_time.h"
#include "lua_ring.h"
#include "lua_stack.h"
#include "lua_codec.h"
#include "lua_table.h"
#include "lua_class.h"
#include "lua_callable.h"
#include "lua_logger.h"
#include "lua_extend.h"
#include "lua_guid.h"
#include "lua_hash.h"

namespace luakit {
    inline luabuf* get_buff();
}

#include "lua_util.h"

namespace luakit {

    const char LIBRARY_HOOKERS[] = "__library_hookers__";
    const char LIBRARY_LOADEDS[] = "__library_loadeds__";

    inline thread_local luabuf t_lbuf;
    inline luabuf* get_buff() {
        return &t_lbuf;
    }

    inline codec_base* lua_codec() {
        luacodec* codec = new luacodec();
        codec->set_buff(&t_lbuf);
        return codec;
    }

    struct lib_hooker {
        virtual void on_lib_load(lua_State* L, cpchar lib) = 0;
    };

    class kit_state;
    void luakit_extendlibs(kit_state* kit);

    class kit_state {
    public:
        kit_state() {
            m_L = luaL_newstate();
            luaL_openlibs(m_L);
            init_luakit(m_L);
            get_logger()->init(m_L);
        }

        kit_state(lua_State* L, bool initlog = false) : m_L(L) {
            if (initlog) get_logger()->init(L);
        }

        void __gc() {}

        void close() {
            if (m_L) {
                lua_close(m_L); 
                m_L = nullptr;
            }
        }

        void init_luakit(lua_State* L) {
            lua_guard g(L);
            lua_getglobal(L, "luakit");
            if (lua_isnil(L, -1)) {
                new_class<kit_state>();
                new_class<codec_base>();
                new_class<class_member>();
                new_class<class_function>();
                new_class<function_wrapper>();
                new_class<slice>(
                    "size", &slice::size,
                    "recv", &slice::recv,
                    "peek", &slice::check,
                    "string", &slice::string
                );
                luakit_extendlibs(this);
                lua_checkstack(L, 1024);
                new_table(LIBRARY_HOOKERS);
                new_table(LIBRARY_LOADEDS);
                lua_table luakit = new_table();
                luakit.set_function("luacodec", lua_codec);
                luakit.set_function("next_id", [&]() { return next_id<uint32_t>(); });
                luakit.set_function("next_id64", [&]() { return next_id<uint64_t>(); });
                luakit.set_function("next_id16", [&]() { return next_id<uint16_t>(); });
                luakit.set_function("decode", [&](lua_State* L) { return decode(L); });
                luakit.set_function("encode", [&](lua_State* L) { return encode(L, get_buff()); });
                luakit.set_function("guid_new", guid_new);
                luakit.set_function("guid_hex", guid_hex);
                luakit.set_function("guid_tohex", guid_tohex);
                luakit.set_function("guid_tobin", guid_tobin);
                luakit.set_function("guid_string", guid_string);
                luakit.set_function("guid_totrace", guid_totrace);
                luakit.set_function("guid_tostring", guid_tostring);
                luakit.set_function("string_toguid", string_toguid);
                luakit.set_function("hex_toguid", string_toguid);
                luakit.set_function("guid_encode", guid_encode);
                luakit.set_function("guid_decode", guid_decode);
                luakit.set_function("guid_source", guid_source);
                luakit.set_function("guid_group", guid_group);
                luakit.set_function("guid_index", guid_index);
                luakit.set_function("guid_time", guid_time);
                luakit.set_function("hash_code", hash_code);
                luakit.set_function("hashkey", lhashkey);
                luakit.set_function("hex_encode", ltohex);
                luakit.set_function("hex_decode", lfromhex);
                luakit.set_function("randomkey", lrandomkey);
                register_lib("luakit", luakit);
            }
        }

        template<typename T>
        void set(cpchar name, T obj) {
            native_to_lua(m_L, obj);
            lua_setglobal(m_L, name);
        }

        template<typename T>
        T get(cpchar name) {
            lua_guard g(m_L);
            lua_getglobal(m_L, name);
            return lua_to_native<T>(m_L, -1);
        }

        void add_library_hooker(lib_hooker* hooker) {
            auto hookers = get<std::vector<void*>>(LIBRARY_HOOKERS);
            auto librarys = get<std::set<sstring>>(LIBRARY_LOADEDS);
            hookers.push_back(hooker);
            for (auto& lib : librarys) {
                hooker->on_lib_load(m_L, lib.c_str());
            }
            set(LIBRARY_HOOKERS, hookers);
        }

        int register_lib(sstring lib, lua_table& table) {
            auto hookers = get<std::vector<void*>>(LIBRARY_HOOKERS);
            auto librarys = get<std::set<sstring>>(LIBRARY_LOADEDS);
            librarys.insert(lib);
            for (auto hooker : hookers) {
                ((lib_hooker*)hooker)->on_lib_load(m_L, lib.c_str());
            }
            set(LIBRARY_LOADEDS, librarys);
            table.push_stack();
            lua_pushvalue(m_L, -1);
            lua_setglobal(m_L, lib.data());
            return 1;
        }

        template<std::unsigned_integral T>
        uint64_t next_id() {
            constexpr uint64_t mask = static_cast<uint64_t>((std::numeric_limits<T>::max)());
            auto t = (++m_serial64) & mask;
            if (t != 0) return t;
            ++m_serial64;
            return 1;
        }

        template <typename F>
        void set_function(cpchar function, F func) {
            lua_push_function(m_L, func);
            lua_setglobal(m_L, function);
        }

        bool get_function(cpchar function) {
            return get_global_function(m_L, function);
        }

        cpchar get_path(cpchar field) {
            lua_guard g(m_L);
            lua_getglobal(m_L, LUA_LOADLIBNAME);
            lua_getfield(m_L, -1, field);
            return lua_tostring(m_L, -1);
        }

        void set_path(cpchar field, cpchar path) {
            if (strcmp(field, "LUA_PATH") == 0) {
                set_lua_path("path", path, LUA_PATH_DEFAULT);
            } else {
                set_lua_path("cpath", path, LUA_CPATH_DEFAULT);
            }
        }

        void set_searchers(global_function fn) {
            lua_guard g(m_L);
            lua_getglobal(m_L, LUA_LOADLIBNAME);
            lua_getfield(m_L, -1, "searchers");
            lua_push_function(m_L, fn);
            lua_rawseti(m_L, -2, 2);
        }

        template <typename... ret_types, typename... arg_types>
        bool call(cpchar function, error_fn efn, std::tuple<ret_types&...>&& rets, arg_types... args) {
            return call_global_function(m_L, function, efn, std::forward<std::tuple<ret_types&...>>(rets), std::forward<arg_types>(args)...);
        }

        bool call(cpchar function, error_fn efn = nullptr) {
            return call_global_function(m_L, function, efn, std::tie());
        }

        bool call(error_fn efn = nullptr) {
            return lua_call_function(m_L, efn, std::tie());
        }

        template <typename... ret_types, typename... arg_types>
        bool table_call(cpchar table, cpchar function, error_fn efn, std::tuple<ret_types&...>&& rets, arg_types... args) {
            return call_table_function(m_L, table, function, efn, std::forward<std::tuple<ret_types&...>>(rets), std::forward<arg_types>(args)...);
        }

        template <typename... ret_types, typename... arg_types>
        bool table_call(cpchar table, cpchar function, error_fn efn, codec_base* codec, std::tuple<ret_types&...>&& rets, arg_types... args) {
            return call_table_function(m_L, table, function, efn, codec, std::forward<std::tuple<ret_types&...>>(rets), std::forward<arg_types>(args)...);
        }

        bool table_call(cpchar table, cpchar function, error_fn efn = nullptr) {
            return call_table_function(m_L, table, function, efn, std::tie());
        }

        template <typename T, typename... ret_types, typename... arg_types>
        bool object_call(T* obj, cpchar function, error_fn efn, std::tuple<ret_types&...>&& rets, arg_types... args) {
            return call_object_function<T>(m_L, obj, function, efn, std::forward<std::tuple<ret_types&...>>(rets), std::forward<arg_types>(args)...);
        }

        template <typename T, typename... ret_types, typename... arg_types>
        bool object_call(T* obj, cpchar function, error_fn efn, codec_base* codec, std::tuple<ret_types&...>&& rets, arg_types... args) {
            return call_object_function<T>(m_L, obj, function, efn, codec, std::forward<std::tuple<ret_types&...>>(rets), std::forward<arg_types>(args)...);
        }

        template <typename T>
        bool object_call(T* obj, cpchar function, error_fn efn = nullptr) {
            return call_object_function<T>(function, obj, efn, std::tie());
        }

        bool run_file(const std::string& filename, error_fn efn = nullptr) {
            return run_file(filename.c_str(), efn);
        }

        bool run_file(cpchar filename, error_fn efn = nullptr) {
            lua_guard g(m_L);
            if (luaL_loadfile(m_L, filename)) {
                if (efn) {
                    efn(lua_tostring(m_L, -1));
                }
                return false;
            }
            return lua_call_function(m_L, efn, 0, 0);
        }

        bool run_script(const std::string& script, error_fn efn = nullptr) {
            return run_script(script.c_str(), efn);
        }

        bool run_script(cpchar script, error_fn efn = nullptr) {
            lua_guard g(m_L);
            if (luaL_loadstring(m_L, script)) {
                if (efn) {
                    efn(lua_tostring(m_L, -1));
                }
                return false;
            }
            return lua_call_function(m_L, efn, 0, 0);
        }

        lua_table new_table(cpchar name = nullptr) {
            lua_guard g(m_L);
            lua_createtable(m_L, 0, 8);
            if (name) {
                lua_pushvalue(m_L, -1);
                lua_setglobal(m_L, name);
            }
            return lua_table(m_L);
        }

        template <typename... arg_types>
        lua_table new_table(cpchar name, arg_types... args) {
            lua_table table = new_table(name);
            table.create_with(std::forward<arg_types>(args)...);
            return table;
        }

        template <typename... enum_value>
        lua_table new_enum(cpchar name, enum_value... args) {
            lua_table table = new_table(name);
            table.create_with(std::forward<enum_value>(args)...);
            return table;
        }

        template<typename T, typename... arg_types>
        void new_class(arg_types... args) {
            lua_wrap_class<T>(m_L, std::forward<arg_types>(args)...);
        }

        template <typename T>
        int push(T v) {
            return native_to_lua(m_L, std::move(v));
        }

        template <typename T>
        reference new_reference(T v) {
            lua_guard g(m_L);
            native_to_lua(m_L, std::move(v));
            return reference(m_L);
        }

        lua_State* L() {
            return m_L;
        }

    protected:
        void set_lua_path(cpchar fieldname, cpchar path, cpchar dft) {
            std::string buffer;
            lua_table package = get<lua_table>(LUA_LOADLIBNAME);
            cpchar dftmark = strstr(path, LUA_PATH_SEP LUA_PATH_SEP);
            if (dftmark != nullptr) {
                if (path < dftmark) {
                    buffer.append(path, dftmark - path);
                    buffer.append(LUA_PATH_SEP);
                }
                buffer.append(dft);
                size_t len = strlen(path);
                if (dftmark < path + len - 2) {
                    buffer.append(LUA_PATH_SEP);
                    buffer.append(dftmark + 2, (path + len - 2) - dftmark);
                }
            } else {
                buffer.append(path);
            }
#ifdef WIN32
            if (strstr(path, LUA_EXEC_DIR)) {
                auto cur_path = std::filesystem::current_path();
                auto temp = std::regex_replace(buffer, std::regex(LUA_EXEC_DIR), cur_path.string());
                package.set(fieldname, temp);
                return;
            }
#endif // WIN32
            package.set(fieldname, buffer);
        }

    protected:
        lua_State* m_L = nullptr;
        uint64_t m_serial64 = 0;
    };

    inline void luakit_extendlibs(kit_state* kit) {
        auto los = kit->get<lua_table>("os");
        los.set_function("setenv", lua_os_setenv);
        auto lstring = kit->get<lua_table>("string");
        lstring.set_function("split", lua_string_split);
        lstring.set_function("title", lua_string_title);
        lstring.set_function("untitle", lua_string_untitle);
        lstring.set_function("ends_with", lua_string_ends_with);
        lstring.set_function("starts_with", lua_string_starts_with);
        lstring.set_function("serialize", [&](lua_State* L) { return serialize(L, get_buff()); });
        lstring.set_function("unserialize", unserialize);
        auto ltable = kit->get<lua_table>("table");
        ltable.set_function("copy", lua_table_copy);
        ltable.set_function("size", lua_table_size);
        ltable.set_function("keys", lua_table_keys);
        ltable.set_function("vals", lua_table_vals);
        ltable.set_function("join", lua_table_join);
        ltable.set_function("kvals", lua_table_kvals);
        ltable.set_function("clean", lua_table_clean);
        ltable.set_function("erase", lua_table_erase);
        ltable.set_function("slice", lua_table_slice);
        ltable.set_function("indexof", lua_table_indexof);
        ltable.set_function("pushback", lua_table_pushback);
        ltable.set_function("deepcopy", lua_table_deepcopy);
        ltable.set_function("is_array", [](lua_State* L) { return is_lua_array(L, 1, true); });
    }
}
