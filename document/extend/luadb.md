# 数据库协议与 BSON（Luadb）

`luadb` 提供 Redis / MySQL / PostgreSQL / MongoDB 的数据库协议 codec，以及 BSON 文档编解码与 MongoDB 特有类型构造。各数据库驱动通过 `socket:set_codec(...)` 挂载对应 codec，以 Lua table 形式收发数据库报文；也可直接调用 `luadb.encode` / `decode` 做 BSON 序列化。库由 `core/quanta/src/dynmic.cpp` 静态注册，业务通过 `require("luadb")` 取得全局表 `luadb`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/luadb/src/luadb.cpp`、`luadb.h` | 注册 `luadb` 库、协议 codec 工厂、BSON 函数与三组枚举，初始化静态数字键表 |
| 协议 codec | `src/redis.h`、`mysql.h`、`pgsql.h`、`mongo.h` | Redis RESP、MySQL、PostgreSQL wire protocol、MongoDB wire protocol + BSON |
| C++ 基础层 | `extend/luakit/include/lua_codec.h` | `codec_base` 抽象，供四个 DB codec 继承 |
| Lua 使用层 | `script/driver/{redis,mysql,pgsql,mongo}.lua`、`script/queue/mongo_mq.lua` | 挂载 DB codec、BSON 特殊类型与游标的 `int64` 包装 |
| Lua 测试 | `server/test/database/luadb_test.lua`、`server/test/database/mongo_test.lua` | BSON 编解码 / 枚举 / codec 工厂测试，MongoDB 驱动集成测试 |

---

## 1. 原理

### 1.1 整体链路

数据库协议 codec 继承 `luakit::codec_base`，通过 `load_packet()` 判定完整报文、`encode` / `decode` 完成协议封包与解包；`rediscodec` 还可串联下层内容 codec（如 `jsoncodec`）处理字符串字段。BSON 编解码既可独立调用，也可由 `mongocodec` 内嵌处理 MongoDB 消息体。

```mermaid
flowchart LR
    subgraph DB codec 链
        A["driver:send(table)"] --> B["DB 协议 codec.encode()"]
        B --> C["内容 codec（如 jsoncodec）"]
        C --> D["字节流 → socket"]
        E["socket 字节流"] --> F["load_packet(): 判帧"]
        F --> G["DB 协议 codec.decode()"]
        G --> H["内容 codec.decode() → Lua table"]
    end

    subgraph BSON 独立编解码
        I["luadb.encode(table)"] --> J["bson::encode()<br/>按值类型写 BSON 元素"]
        J --> K["BSON 二进制串"]
        L["luadb.decode(bytes)"] --> M["bson::decode()<br/>按 BSON_TYPE 读元素"]
        M --> N["Lua table"]
    end

    subgraph 特殊类型
        O["luadb.objectid / int64 / date / binary / regex"]
        O --> P["带标记的 Lua table"]
        P --> J
    end
```

关键设计点：

1. **线程级实例**：`tbson`（`bson`）与 `lbbuf`（`luabuf`）都是 `thread_local`，各 DB codec 通过 `get_buff()` 取线程级缓冲，无锁且跨调用复用。
2. **codec 链**：`rediscodec(codec)` 持有下层内容 codec；`mongocodec()` 内部持有 `bson` 实例处理 body。socket 只与最外层 codec 交互。
3. **特殊类型用带标记 table 表示**：ObjectId / Int64 / Date / Binary / Regex 通过带特定字段的 Lua table 表达，`pack_*` / `read_*` 负责识别并写入 / 读出对应 BSON 类型。
4. **静态数字键表**：`init_static_bson()` 预生成 0..1023 的数字字符串（`max_bson_index = 1024`），encode 对小整数键直接查表，避免格式化开销。

### 1.2 协议 codec 分类

| 工厂函数 | 协议 | 角色 | 底层类 |
| --- | --- | --- | --- |
| `luadb.rediscodec(codec)` | Redis RESP | 客户端 | `rdscodec` |
| `luadb.mysqlcodec(session_id)` | MySQL | 客户端 | `mysqlscodec` |
| `luadb.pgsqlcodec()` | PostgreSQL | 客户端 | `pgsqlscodec` |
| `luadb.mongocodec()` | MongoDB | 客户端 | `mgocodec` |

`codec_base` 的虚接口说明见 [Lua 工具库](../core/luakit.md) §1.2。

### 1.3 BSON 类型映射

`BSON_TYPE` 枚举：`BSON_EOO`、`BSON_REAL`、`BSON_STRING`、`BSON_DOCUMENT`、`BSON_ARRAY`、`BSON_BINARY`、`BSON_OBJECTID`、`BSON_BOOLEAN`、`BSON_DATE`、`BSON_NULL`、`BSON_REGEX`、`BSON_JSCODE`、`BSON_INT32`、`BSON_INT64`、`BSON_INT128`、`BSON_MINKEY`、`BSON_MAXKEY`。

Lua 值与 BSON 类型的对应：

| Lua 值 | BSON 类型 | 说明 |
| --- | --- | --- |
| `number`（整数） | `INT32` / `INT64` | 由 `luadb.int64()` 显式构造 INT64 |
| `number`（浮点） | `REAL` | double |
| `string` | `STRING` | 字符串 |
| `boolean` | `BOOLEAN` | true / false |
| `nil` | `NULL` | 空值 |
| `table`（普通） | `DOCUMENT` | 嵌套文档 |
| `table`（数组） | `ARRAY` | 数组 |
| `luadb.objectid()` | `OBJECTID` | 12 字节 ObjectId |
| `luadb.int64(v)` | `INT64` | 64 位整数 |
| `luadb.date(v)` | `DATE` | 日期（内部 ×1000 转毫秒） |
| `luadb.binary()` | `BINARY` | 二进制数据 |
| `luadb.regex()` | `REGEX` | 正则表达式 |

> `luadb.date(value)` 内部把传入值乘 1000（秒 → 毫秒）后写入，`pack_date()` 同样对 `date` 字段 ×1000。业务传秒级时间戳即可。

- `luadb.objectid(hexstr)`：把 24 字符十六进制串转成 12 字节 ObjectId（`write_objectid`）；解码时 `read_objectid` 转回十六进制串。
- `mongocodec()` 负责 MongoDB wire protocol 的消息头 + BSON 请求 / 响应封包解包；`script/driver/mongo.lua` 以 `self.codec = luadb.mongocodec()` 挂载。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/luadb/src/luadb.cpp
namespace luadb {
    int open_luadb(lua_State* L);
}
extern "C" LUALIB_API int luaopen_luadb(lua_State* L);  // 先 init_static_bson()
```

`open_luadb()` 注册四个 DB codec 工厂、BSON 函数与 3 组枚举（`pgsql_type_f`、`auth_type_t`、`BSON_TYPE`），`register_lib("luadb", ...)` 设为全局；`dynmic.cpp` 静态注册，业务用 `require("luadb")` 取得该表。

#### 2.1.2 核心类

```cpp
// extend/luadb/src/redis.h / mysql.h / pgsql.h / mongo.h
class rdscodec : public codec_base { void set_codec(codec_base* codec); };
class mysqlscodec : public codec_base { /* session_id 关联认证握手 */ };
class pgsqlscodec : public codec_base { /* PostgreSQL wire protocol */ };
class mgocodec : public codec_base { void set_bson(bson* bson); };
class bson {
    int encode(lua_State* L);
    int decode(lua_State* L);
    int pairs(lua_State* L);
    int objectid(lua_State* L);
    int int64(lua_State* L, int64_t value);
    int date(lua_State* L, int64_t value);    // 内部 ×1000
    int binary(lua_State* L);
    int regex(lua_State* L);
};
```

### 2.2 Lua 层 API

#### 2.2.1 协议 codec 工厂

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `luadb.rediscodec(codec)` | 下层内容 codec | codec | Redis RESP codec |
| `luadb.mysqlcodec(session_id)` | 会话 ID | codec | MySQL codec（关联认证握手） |
| `luadb.pgsqlcodec()` | 无 | codec | PostgreSQL codec |
| `luadb.mongocodec()` | 无 | codec | MongoDB wire protocol codec |

#### 2.2.2 BSON 函数

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `luadb.encode(table)` | Lua table | BSON 二进制串 | table → BSON 文档 |
| `luadb.decode(bytes)` | BSON 二进制串 | Lua table | BSON 文档 → table |
| `luadb.pairs(...)` | — | — | 成对处理（见 `mongo.h` 的 `pairs` 实现） |
| `luadb.objectid(hexstr)` | 24 字符十六进制串 | ObjectId 标记 table | MongoDB ObjectId |
| `luadb.int64(value)` | 整数 | Int64 标记 table | 64 位整数 |
| `luadb.date(seconds)` | 秒级时间戳 | Date 标记 table | 内部 ×1000 转毫秒 |
| `luadb.binary(data)` | 二进制数据 | Binary 标记 table | BSON binary |
| `luadb.regex(pattern, options)` | 模式；选项 | Regex 标记 table | BSON regex |

#### 2.2.3 枚举

| 枚举表 | 用途 |
| --- | --- |
| `luadb.BSON_TYPE` | BSON 元素类型（见 §1.3） |
| `luadb.pgsql_type_f` | PostgreSQL 帧类型：`BIND`、`SYNC`、`CLOSE`、`QUERY`、`PARSE`、`FLUSH`、`EXECUTE`、`DISCRIBE`、`PASSWORD`、`FUNC_CALL`、`STARTUP` |
| `luadb.auth_type_t` | 认证类型：`OK`、`V5`、`MD5`、`SCM`、`GSS`、`SSPI`、`SASL`、`CLEARTEXT`、`SASL_FINAL`、`GSS_CONTINUE`、`SASL_CONTINUE` |

---

## 3. 用法

### 3.1 数据库驱动挂载 codec

```lua
-- script/driver/redis.lua
local jsoncodec  = json.jsoncodec
local rediscodec = luadb.rediscodec
socket:set_codec(rediscodec(self.jcodec))   -- RESP + JSON codec 串联

-- script/driver/mysql.lua
local mysqlcodec = luadb.mysqlcodec
socket:set_codec(mysqlcodec(session_id))

-- script/driver/pgsql.lua
local pgsqlcodec = luadb.pgsqlcodec
socket:set_codec(pgsqlcodec())
```

### 3.2 BSON 独立编解码与特殊类型

```lua
local luadb = require("luadb")

local doc = {
    name = "alice",
    age = 30,
    tags = { "a", "b" },
    nested = { level = 10 },
    oid = luadb.objectid("507f1f77bcf86cd799439011"),
    counter = luadb.int64(9223372036854775807),
    created = luadb.date(quanta.now),          -- 秒级，内部转毫秒
    payload = luadb.binary("raw bytes"),
    pattern = luadb.regex("^hello", "i"),
}
local bytes = luadb.encode(doc)
local back = luadb.decode(bytes)
log_info("{} / {}", back.name, back.nested.level)
```

### 3.3 MongoDB 驱动集成

`script/driver/mongo.lua` / `script/queue/mongo_mq.lua` 的做法：

```lua
local luadb = require("luadb")
local bint64 = luadb.int64

-- 连接时设置 codec
self.codec = luadb.mongocodec()

-- 游标 ID 是大整数，用 int64 包装
local new_cur_id = bint64(cursor.id)
```

### 3.4 注意事项

1. **`require("luadb")`**：C 库名与全局表名都是 `luadb`，由引擎静态注册，业务按需 `require("luadb")` 取表。
2. **`date` 用秒传**：`luadb.date(v)` 内部 `v * 1000`，传入秒级时间戳；误传毫秒会放大 1000 倍。
3. **Int64 需显式构造**：Lua number 默认按 INT32 / REAL 编码，超过 32 位或需 INT64 时用 `luadb.int64()`。
4. **特殊类型是带标记 table**：ObjectId / Binary / Regex 等返回带特定字段的 Lua table，应按原样传回 `encode`，不要手动改字段。
5. **复用缓冲**：`bson` 实例与缓冲是 `thread_local`，编码结果字符串应及时使用或拷贝。
6. **codec 与独立编解码二选一**：挂了 `mongocodec` 的 socket 收发 table 时自动编解码，无需再手动 `luadb.encode` / `decode`。
7. **测试参考**：`server/test/database/luadb_test.lua` 覆盖枚举、BSON 往返与 codec 工厂；`mongo_test.lua` 覆盖 MongoDB 驱动集成（依赖 MongoDB 服务）。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/luadb/src/luadb.cpp` | `luadb` 库注册入口、四个 codec 工厂、BSON 函数与枚举 |
| `extend/luadb/src/luadb.h` | 线程级 `ldbuf` 缓冲与各协议头文件汇总 |
| `extend/luadb/src/redis.h`、`mysql.h`、`pgsql.h`、`mongo.h` | Redis / MySQL / PostgreSQL / MongoDB 协议 codec、BSON 编解码与特殊类型处理 |
| `extend/luakit/include/lua_codec.h` | `codec_base` 抽象，供四个 DB codec 继承 |
| `core/quanta/src/dynmic.cpp` | 静态注册 `luadb` |
| `script/driver/{redis,mysql,pgsql,mongo}.lua` | 挂载 DB codec、BSON 特殊类型与游标 ID |
| `script/queue/mongo_mq.lua` | 消息队列使用 `luadb.date` 与 `luakit.guid_new` |
| `server/test/database/luadb_test.lua`、`mongo_test.lua` | BSON 编解码 / 枚举 / codec 工厂与 MongoDB 集成测试 |

**调用链速查**

```text
require("luadb") → luadb 全局表

协议 codec（挂在 socket 上）:
  socket:set_codec(luadb.rediscodec(codec) / mysqlcodec(session_id)
                   / pgsqlcodec() / mongocodec())
      └─ codec_base.load_packet() → 判帧
      └─ codec_base.encode/decode() → 协议解析 → 内容 codec → Lua table

独立 BSON 编解码:
  luadb.encode(table) → bson::encode() → BSON 元素 → string
  luadb.decode(bytes) → bson::decode() → 按 BSON_TYPE → Lua table

特殊类型:
  luadb.objectid/int64/date/binary/regex → 带标记 table → pack_* → BSON 类型
```
