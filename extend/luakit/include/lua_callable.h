#pragma once

#include "lua_stack.h"
#include "lua_codec.h"
#include "lua_function.h"
#include "lua_reference.h"

namespace luakit {

    class callable : public reference {
    public:
        callable() noexcept = default;

        callable(lua_State* L) {
            m_L = main_thread(L);
            if (lua_is_callable(L, -1)) {
                m_index = luaL_ref(L, LUA_REGISTRYINDEX);
            } else {
                lua_pop(L, 1);
            }
        }

        template <typename... arg_types>
        bool call(error_fn efn, arg_types&&... args) const {
            return invoke_impl(efn, nullptr, std::tie(), std::forward<arg_types>(args)...);
        }
        
        template <typename... arg_types>
        bool call(codec_base* codec, error_fn efn, arg_types&&... args) const {
            return invoke_impl(efn, codec, std::tie(), std::forward<arg_types>(args)...);
        }

        template <typename... ret_types, typename... arg_types>
        bool call(error_fn efn, std::tuple<ret_types&...>&& rets, arg_types&&... args) const {
            return invoke_impl(efn, nullptr, std::forward<std::tuple<ret_types&...>>(rets), std::forward<arg_types>(args)...);    
        }

        template <typename... ret_types, typename... arg_types>
        bool call(codec_base* codec, error_fn efn, std::tuple<ret_types&...>&& rets, arg_types&&... args) const {
            return invoke_impl(efn, codec, std::forward<std::tuple<ret_types&...>>(rets), std::forward<arg_types>(args)...);    
        }

    protected:
        template <typename... ret_types, typename... arg_types>
        bool invoke_impl(error_fn efn, codec_base* codec, std::tuple<ret_types&...>&& rets, arg_types&&... args) const {
            if (valid()) {
                lua_guard g(m_L);
                lua_rawgeti(m_L, LUA_REGISTRYINDEX, m_index);
                if (codec) {
                    return lua_call_function(m_L, efn, codec, std::forward<std::tuple<ret_types&...>>(rets), std::forward<arg_types>(args)...);
                }
                return lua_call_function(m_L, efn, std::forward<std::tuple<ret_types&...>>(rets), std::forward<arg_types>(args)...);
            }
            return false;
        }

    };

    template <typename T> requires std::same_as<T, callable>
    int native_to_lua(lua_State* L, T cb) {
        if (cb.push_stack() == 0) {
            lua_pushnil(L);
        }
        return 1;
    }

    template <typename T> requires std::same_as<T, callable>
    T lua_to_native(lua_State* L, int i) {
        lua_guard g(L);
        lua_pushvalue(L, i);
        return T(L);
    }
}
