#pragma once
#include <map>

#include "lua_kit.h"

using namespace std;
using namespace luakit;

namespace luadb {
    inline thread_local luabuf ldbuf;

    inline luabuf* get_buff() {
        return &ldbuf;
    }
}

#include "redis.h"
#include "mysql.h"
#include "pgsql.h"
#include "mongo.h"
