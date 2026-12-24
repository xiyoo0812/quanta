# BSON 编解码（BSON）

`bson` 是 Quanta 引擎的 BSON（Binary JSON）扩展库，服务于 MongoDB 驱动：把 Lua table 编码成 BSON 文档、把 BSON 解回 Lua table，并提供 `mongocodec` 挂到 MongoDB socket 上做透明编解码。它还提供 ObjectId、Int64、Date、Binary、Regex 等 MongoDB 特有类型的构造，导出为全局表 `bson`（底层库名 `lbson`）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/lbson/src/lbson.cpp` | 注册 `bson` 库、`BSON_TYPE` 枚举、特殊类型构造与 `mongocodec` 工厂 |
| C++ 编解码层 | `extend/lbson/src/bson.h` | BSON 文档编解码、`mgocodec`（MongoDB  wire protocol） |
| C++ 基础层 | `extend/luakit/include/lua_codec.h` | `codec_base`，`mgocodec` 继承它 |
| Lua 使用层 | `script/driver/mongo.lua` | 用 `mongocodec()` 作连接 codec、`bson.int64` 处理游标 ID |
| Lua 测试 | `server/test/database/mongo_test.lua` | MongoDB 驱动集成测试 |

---

## 1. 原理

### 1.1 整体链路

BSON 是 MongoDB 的二进制文档格式。`bson.encode` / `decode` 做 table ↔ BSON 文档转换；`mongocodec` 则进一步封装 MongoDB 的 wire protocol（消息头 + 请求 / 响应），让 socket 直接收发 Lua 表。

```mermaid
flowchart LR
    subgraph 独立编解码
        A["bson.encode(table)"] --> B["bson::encode()<br/>按值类型写 BSON 元素"]
        B --> C["BSON 二进制串"]
        D["bson.decode(bytes)"] --> E["bson::decode()<br/>按 BSON_TYPE 读元素"]
        E --> F["Lua table"]
    end

    subgraph MongoDB codec
        G["socket 发送 table"] --> H["mgocodec.encode()<br/>wire header + BSON body"]
        H --> I["MongoDB 服务端"]
        I --> J["mgocodec.decode()<br/>解 wire header + BSON body"]
        J --> K["Lua table 返回值"]
    end

    subgraph 特殊类型
        L["bson.objectid / int64 / date / binary / regex"]
        L --> M["带标记的 Lua table"]
        M --> B
    end
```

关键设计点：

1. **线程级实例**：`bson tbson` 与 `luabuf lbbuf` 都是 `thread_local`，无锁且跨调用复用缓冲。
2. **特殊类型用带标记 table 表示**：ObjectId / Int64 / Date / Binary / Regex 通过带特定字段（如 `binary`、`date`、`regex`）的 Lua table 表达；`pack_*` / `read_*` 函数识别并写入 / 读出对应 BSON 类型。
3. **`mgocodec` 串联 BSON**：`mongocodec()` 创建的 codec 内部持有 `bson` 实例，作为 MongoDB socket 的协议 codec。

### 1.2 BSON 类型映射

`BSON_TYPE` 枚举（部分）：`BSON_EOO`、`BSON_REAL`、`BSON_STRING`、`BSON_DOCUMENT`、`BSON_ARRAY`、`BSON_BINARY`、`BSON_OBJECTID`、`BSON_BOOLEAN`、`BSON_DATE`、`BSON_NULL`、`BSON_REGEX`、`BSON_JSCODE`、`BSON_INT32`、`BSON_INT64`、`BSON_INT128`、`BSON_MINKEY`、`BSON_MAXKEY`。

Lua 值与 BSON 类型的对应：

| Lua 值 | BSON 类型 | 说明 |
| --- | --- | --- |
| `number`（整数） | `INT32` / `INT64` | 由 `bson.int64()` 显式构造 INT64 |
| `number`（浮点） | `REAL` | double |
| `string` | `STRING` | 字符串 |
| `boolean` | `BOOLEAN` | true / false |
| `nil` | `NULL` | 空值 |
| `table`（普通） | `DOCUMENT` | 嵌套文档 |
| `table`（数组） | `ARRAY` | 数组 |
| `bson.objectid()` | `OBJECTID` | 12 字节 ObjectId |
| `bson.int64(v)` | `INT64` | 64 位整数 |
| `bson.date(v)` | `DATE` | 日期（内部 ×1000 转毫秒） |
| `bson.binary()` | `BINARY` | 二进制数据 |
| `bson.regex()` | `REGEX` | 正则表达式 |

> `bson.date(value)` 内部把传入值乘 1000（秒 → 毫秒）后写入，`pack_date()` 同样对 `date` 字段 ×1000。业务传秒级时间戳即可。

### 1.3 ObjectId 与数字键优化

- `bson.objectid(hexstr)`：把 24 字符十六进制串转成 12 字节 ObjectId（`write_objectid`）；解码时 `read_objectid` 转回十六进制串。
- 数字字符串键优化：`max_bson_index = 1024`，`init_static_bson()` 预生成 0..1023 的数字字符串（如 `"0"`、`"1"`），encode 时对小整数键直接查表，避免格式化开销。

### 1.4 mongocodec

`mongocodec()` 创建 `mgocodec` codec，它继承 `codec_base`，内部用 `bson` 实例处理 body。挂到 MongoDB socket 后，业务以 Lua table 形式收发消息，codec 负责 MongoDB wire protocol 的封包 / 解包。`script/driver/mongo.lua` 的 `self.codec = bson.mongocodec()` 就是这种用法。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/lbson/src/lbson.cpp
namespace lbson {
    int open_lbson(lua_State* L);
}
extern "C" LUALIB_API int luaopen_lbson(lua_State* L);  // 先 init_static_bson()
```

`open_lbson()` 注册全部函数、`BSON_TYPE` 枚举与 `mongocodec` 工厂；`register_lib("bson", ...)` 设为全局。需 `require("lbson")` 加载。

#### 2.1.2 核心类

```cpp
// extend/lbson/src/bson.h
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
class mgocodec : public codec_base {
    void set_bson(bson* bson);
};
```

### 2.2 Lua 层 API

#### 2.2.1 `bson` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `bson.encode(table)` | Lua table | BSON 二进制串 | table → BSON 文档 |
| `bson.decode(bytes)` | BSON 二进制串 | Lua table | BSON 文档 → table |
| `bson.pairs(...)` | — | — | 成对处理（见 `bson.h` 的 `pairs` 实现） |
| `bson.objectid(hexstr)` | 24 字符十六进制串 | ObjectId 标记 table | MongoDB ObjectId |
| `bson.int64(value)` | 整数 | Int64 标记 table | 64 位整数 |
| `bson.date(seconds)` | 秒级时间戳 | Date 标记 table | 内部 ×1000 转毫秒 |
| `bson.binary(data)` | 二进制数据 | Binary 标记 table | BSON binary |
| `bson.regex(pattern, options)` | 模式；选项 | Regex 标记 table | BSON regex |
| `bson.mongocodec()` | 无 | codec 对象 | MongoDB wire protocol codec |

#### 2.2.2 枚举

`bson.BSON_TYPE`：见 §1.2 的类型列表（含 `BSON_EOO`、`BSON_DOCUMENT`、`BSON_OBJECTID`、`BSON_MINKEY` 等）。

---

## 3. 用法

### 3.1 基本编解码

```lua
local bson = require("lbson")

local doc = {
    name = "alice",
    age = 30,
    tags = { "a", "b" },
    nested = { level = 10 },
}
local bytes = bson.encode(doc)
local back = bson.decode(bytes)
log_info("{} / {}", back.name, back.nested.level)
```

### 3.2 特殊类型

```lua
local oid = bson.objectid("507f1f77bcf86cd799439011")
local big = bson.int64(9223372036854775807)
local when = bson.date(quanta.now)          -- 秒级，内部转毫秒
local bin = bson.binary("raw bytes")
local reg = bson.regex("^hello", "i")

local doc = { _id = oid, counter = big, created = when, payload = bin, pattern = reg }
local bytes = bson.encode(doc)
```

### 3.3 MongoDB 驱动集成

`script/driver/mongo.lua` 的做法：

```lua
local bson = require("lbson")
local bint64 = bson.int64

-- 连接时设置 codec
self.codec = bson.mongocodec()

-- 游标 ID 是大整数，用 bson.int64 包装
local new_cur_id = bint64(cursor.id)
```

### 3.4 注意事项

1. **先 `require("lbson")`**：C 库名是 `lbson`，注册后全局表名是 `bson`。
2. **`date` 用秒传**：`bson.date(v)` 内部 `v * 1000`，传入秒级时间戳；误传毫秒会放大 1000 倍。
3. **Int64 需显式构造**：Lua number 默认按 INT32 / REAL 编码，超过 32 位或需 INT64 时用 `bson.int64()`。
4. **特殊类型是带标记 table**：ObjectId / Binary / Regex 等返回带特定字段的 Lua table，应按原样传回 `encode`，不要手动改字段。
5. **复用缓冲**：`bson` 实例与缓冲是 `thread_local`，编码结果字符串应及时使用或拷贝。
6. **codec 与独立编解码二选一**：挂了 `mongocodec` 的 socket 收发 table 时自动编解码，无需再手动 `bson.encode` / `decode`。
7. **测试参考**：`server/test/database/mongo_test.lua` 覆盖 MongoDB 驱动集成（依赖 MongoDB 服务）。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/lbson/src/lbson.cpp` | `bson` 库注册入口、特殊类型构造、`BSON_TYPE` 枚举、`mongocodec` 工厂 |
| `extend/lbson/src/bson.h` | BSON 文档编解码、`mgocodec`、ObjectId / Int64 / Date / Binary / Regex 处理 |
| `extend/lbson/lbson.lmak`、`lbson.mak`、`lbson.vcxproj` | bson 模块构建配置 |
| `extend/luakit/include/lua_codec.h` | `codec_base` 抽象，供 `mgocodec` 继承 |
| `script/driver/mongo.lua` | `require("lbson")`、`bson.mongocodec()`、`bson.int64` 游标 ID |
| `server/test/database/mongo_test.lua` | MongoDB 驱动集成测试 |

**调用链速查**

```text
require("lbson")
  └─ 独立编解码:
      bson.encode(table) → bson::encode() → BSON 元素 → string
      bson.decode(bytes) → bson::decode() → 按 BSON_TYPE → Lua table

  特殊类型:
      bson.objectid/int64/date/binary/regex → 带标记 table → pack_* → BSON 类型

  MongoDB codec:
      socket:set_codec(bson.mongocodec()) → mgocodec
          └─ encode(): wire header + BSON body
          └─ decode(): wire header + BSON body → Lua table
```
