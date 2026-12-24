#pragma once

#include "lua_function.h"

namespace luakit {

    template<typename T>
    struct has_member_gc {
        template<typename U> static auto check_gc(int) -> decltype(std::declval<U>().__gc(), std::true_type());
        template<typename U> static std::false_type check_gc(...);
        enum { value = std::is_same<decltype(check_gc<T>(0)), std::true_type>::value };
    };

    //类成员函数包装器
    struct class_function {
        object_function func;
    };

    template <typename T>
    int lua_class_method(lua_State* L) {
        auto* fn = lua_to_object<class_function*>(L, lua_upvalueindex(1));
        if (fn) {
            T* obj = lua_to_object<T*>(L, 1);
            if (obj) {
                return fn->func(obj, L);
            } else {
                luaL_error(L, "call class method without self object");
                return 0;
            }
        }
        return 0;
    }

    //类成员（变量）包装器
    using member_wrapper = std::function<void(lua_State*, void*)>;
    //C++属性成员导出lua辅助器
    struct lua_export_helper {
        template <typename T, typename MT>
        static member_wrapper getter(MT T::* member) {
            return [=](lua_State* L, void* obj) {
                native_to_lua<MT>(L, ((T*)obj)->*member);
            };
        }
        template <typename T, typename MT>
        static member_wrapper setter(MT T::* member) {
            return [=](lua_State* L, void* obj) {
                ((T*)obj)->*member = lua_to_native<MT>(L, -1);
            };
        }
    };

    //类属性的描述信息
    struct class_member {
        member_wrapper getter = nullptr;
        member_wrapper setter = nullptr;
    };

    template <typename T>
    int lua_class_index(lua_State* L) {
        T* obj = lua_to_object<T*>(L, 1);
        if (!obj || !lua_getmetatable(L, 1)) {
            lua_pushnil(L);
            return 1;
        }
        cpchar key = lua_tostring(L, 2);
        if (!key) {
            lua_pushnil(L);
            return 1;
        }
        lua_pushstring(L, key);
        lua_rawget(L, -2);
        if (lua_isfunction(L, -1)) {
            //方法为元表共享函数，直接返回，不创建新闭包
            lua_remove(L, -2);
            return 1;
        }
        auto member = lua_to_object<class_member*>(L, -1);
        lua_pop(L, 2);
        if (!member) {
            lua_pushnil(L);
            return 1;
        }
        member->getter(L, obj);
        return 1;
    }

    template <typename T>
    int lua_class_newindex(lua_State* L) {
        if (!lua_getmetatable(L, 1)) return 0;
        T* obj = lua_to_object<T*>(L, 1);
        if (!obj) return 0;
        cpchar key = lua_tostring(L, 2);
        if (!key) return 0;

        lua_pushstring(L, key);
        lua_rawget(L, -2);
        auto member = lua_to_object<class_member*>(L, -1);
        lua_pop(L, 2);
        if (!member) {
            //方法名或自定义字段赋值：直接写入对象自身（rawset）
            lua_rawset(L, -3);
            return 0;
        }
        if (member->setter) {
            member->setter(L, obj);
        }
        return 0;
    }

    template <typename T>
    int lua_class_gc(lua_State* L) {
        T* obj = lua_to_object<T*>(L, 1);
        if (!obj) return 0;
        if constexpr (has_member_gc<T>::value) {
            obj->__gc();
        } else {
            delete obj;
        }
        return 0;
    }

    //class memeber wrapper
    //-------------------------------------------------------------------------------
    template <typename T>
    inline void lua_wrap_member(lua_State* L) {}

    template <typename T, typename MT>
    void lua_wrap_member(lua_State* L, cpchar name, MT member) {
        lua_pushstring(L, name);
        if constexpr (std::is_member_function_pointer_v<MT>) {
            lua_push_object(L, new class_function{ lua_adapter(member) });
            lua_pushcclosure(L, &lua_class_method<T>, 1);
        } else {
            lua_push_object(L, new class_member({ lua_export_helper::getter(member), lua_export_helper::setter(member) }));
        }
        lua_rawset(L, -3);
    }

    template <typename T, typename MT, typename... arg_types>
    void lua_wrap_member(lua_State* L, cpchar name, MT member, arg_types&&... args) {
        lua_wrap_member<T>(L, name, member);
        lua_wrap_member<T>(L, std::forward<arg_types>(args)...);
    }

    template <typename T, typename... arg_types>
    void lua_wrap_class(lua_State* L, arg_types... args) {
        lua_guard g(L);
        auto meta_name = lua_get_meta_name<T>();
        luaL_getmetatable(L, meta_name);
        if (lua_isnil(L, -1)) {
            //创建类元表以及基础元方法
            luaL_Reg meta[] = {
                {"__gc", &lua_class_gc<T>},
                {"__index", &lua_class_index<T>},
                {"__newindex", &lua_class_newindex<T>},
                {NULL, NULL}
            };
            lua_pop(L, 1);
            luaL_newmetatable(L, meta_name);
            luaL_setfuncs(L, meta, 0);
            //注册类成员
            static_assert(sizeof...(args) % 2 == 0, "You must have an even number of arguments for a key, value ... list.");
            lua_wrap_member<T>(L, std::forward<arg_types>(args)...);
        }
    }

}
