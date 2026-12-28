#pragma once

#include "lua_extend.h"

namespace luakit {

    inline char fromhex(unsigned char x) {
        if (x >= 'A' && x <= 'Z') return x - 'A' + 10;
        else if (x >= 'a' && x <= 'z') return x - 'a' + 10;
        else if (x >= '0' && x <= '9') return x - '0';
        else return x;
    }

    static uint8_t* alloc_buff(size_t sz) {
        auto buf = get_buff();
        return buf->peek_space(sz);
    }

    static int tohex(lua_State* L, upchar text, size_t sz, int index) {
        static char hex[] = "0123456789abcdef";
        char tmp[UCHAR_MAX];
        char* buffer = tmp;
        if (sz > UCHAR_MAX / 2) {
            buffer = (char*)lua_newuserdata(L, sz * 2);
        }
        for (size_t i = 0; i < sz; i++) {
            buffer[i * 2] = hex[text[i] >> 4];
            buffer[i * 2 + 1] = hex[text[i] & 0xf];
        }
        push_string(L, (cpchar)buffer, sz * 2, index);
        return 1;
    }

    static int ltohex(lua_State* L) {
        size_t sz = 0;
        upchar text = (upchar)luaL_tolstring(L, 1, &sz);
        return tohex(L, text, sz, 2);
    }

    static int lfromhex(lua_State* L) {
        size_t sz = 0;
        upchar text = (upchar)luaL_checklstring(L, 1, &sz);
        if (sz & 1) {
            return luaL_error(L, "Invalid hex text size %zu", sz);
        }
        size_t len = sz / 2;
        auto buffer = alloc_buff(len);
        for (size_t i = 0; i < sz; i += 2) {
            char hi = fromhex(text[i]);
            char low = fromhex(text[i + 1]);
            if (hi > 16 || low > 16) {
                return luaL_error(L, "Invalid hex text: %s", text);
            }
            buffer[i / 2] = hi << 4 | low;
        }
        push_string(L, (cpchar)buffer, len, 2);
        return 1;
    }

    static int lrandomkey(lua_State* L) {
        int size = luaL_optinteger(L, 1, 12);
        auto tmp = alloc_buff(size);
        for (int i = 0; i < size; i++) {
            tmp[i] = rand() & 0xff;
        }
        if (lua_toboolean(L, 2)) {
            return tohex(L, (upchar)tmp, size, 3);
        }
        push_string(L, (cpchar)tmp, size, 3);
        return 1;
    }
}
