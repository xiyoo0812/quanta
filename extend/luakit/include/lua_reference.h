#pragma once

#include "lua_function.h"

namespace luakit {
    //reference
    struct reference {
    public:
        reference() noexcept = default;

        reference(lua_State* L) : m_L(L) {
            m_index = luaL_ref(m_L, LUA_REGISTRYINDEX);
        }

        reference(const reference& ref) noexcept {
            ref_from(ref);
        }

        reference(reference&& ref) noexcept {
            move_from(ref);
        }

        reference& operator=(const reference& ref) noexcept {
            if (this != &ref) {
                unref();
                ref_from(ref);
            }
            return *this;
        }

        reference& operator=(reference&& ref) noexcept {
            if (this != &ref) {
                unref();
                move_from(ref);
            }
            return *this;
        }

        ~reference() {
            unref();
        }

        bool valid() const {
            return m_L && m_index != LUA_NOREF && m_index != LUA_REFNIL;
        }

        explicit operator bool() const {
            return valid();
        }

        int push_stack() const {
            if (valid()) {
                lua_rawgeti(m_L, LUA_REGISTRYINDEX, m_index);
                return 1;
            }
            return 0;
        }

    protected:
        void ref_from(const reference& ref) noexcept {
            m_L = ref.m_L;
            if (ref.valid()) {
                lua_guard g(m_L);
                lua_rawgeti(m_L, LUA_REGISTRYINDEX, ref.m_index);
                m_index = luaL_ref(m_L, LUA_REGISTRYINDEX);
            } else {
                m_index = LUA_NOREF;
            }
        }

        void move_from(reference& ref) noexcept {
            m_L = ref.m_L;
            m_index = ref.m_index;
            ref.m_L = nullptr;
            ref.m_index = LUA_NOREF;
        }

        void unref() noexcept {
            if (valid()) {
                luaL_unref(m_L, LUA_REGISTRYINDEX, m_index);
            }
            m_L = nullptr;
            m_index = LUA_NOREF;
        }

    protected:
        lua_State*  m_L = nullptr;
        int32_t     m_index = LUA_NOREF;
    };

    template <typename T> requires std::same_as<T, reference>
    int native_to_lua(lua_State* L, T r) {
        if (r.push_stack() == 0) {
            lua_pushnil(L);
        }
        return 1;
    }

    template <typename T> requires std::same_as<T, reference>
    T lua_to_native(lua_State* L, int i) {
        lua_guard g(L);
        lua_pushvalue(L, i);
        return T(L);
    }
}
