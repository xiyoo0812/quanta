# 协议编解码（Codec）

`codec` 是 Quanta 引擎的协议编解码基础库，也是整个网络层的基石：它提供 **HTTP / HTTP2 / gRPC / WebSocket / Redis / MySQL / PostgreSQL 协议 codec**，以及 **GUID、哈希、位集（bitset）、URL / Hex / XOR 工具**。网络驱动（`http_*`、`ws_*`、`redis`、`mysql`、`pgsql`）都通过 `socket:set_codec(...)` 挂载这里的 codec 完成协议解析。库由 `kernel.lua` 静态加载，导出为全局表 `codec`（底层库名 `lcodec`）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/lcodec/src/lcodec.cpp` | 注册 `codec` 库、各协议 codec 工厂、GUID / 哈希 / bitset / 工具函数、枚举 |
| C++ 协议层 | `src/http.h`、`http2.h`、`websocket.h`、`redis.h`、`mysql.h`、`pgsql.h`、`hpack.h` | 各协议编解码实现 |
| C++ 工具层 | `src/guid.h`、`hash.h`、`bitset.h`、`url.h`、`lcodec.h` | GUID、哈希、位集、URL 编码等 |
| C++ 基础层 | `extend/luakit/include/lua_codec.h` | `codec_base` 抽象与缓冲管理 |
| Lua 使用层 | `script/driver/{redis,mysql,pgsql}.lua`、`network/{http,ws,grpc}_*.lua` | 挂载 codec、content codec |
| Lua 测试 | `server/test/codec/codec_test.lua` | 哈希、GUID、hex、bitset 用例 |

---

## 1. 原理

### 1.1 整体链路

`codec` 的核心是 `codec_base` 抽象：`encode(L, index, len)` 把 Lua 值编码成字节流，`decode(L)` 把字节流解回 Lua 值，`load_packet()` 判断一个完整报文的长度。各协议 codec 继承它并串成链（如 TLS → HTTP → JSON）。

```mermaid
flowchart LR
    subgraph 协议 codec 链
        A["socket:send(table)"] --> B["外层 codec（TLS/WebSocket）"]
        B --> C["协议 codec（HTTP/Redis/MySQL/PG）"]
        C --> D["内容 codec（json/protobuf）"]
        D --> E["字节流 → 网络"]
    end

    subgraph 反向
        F["网络字节流"] --> G["load_packet(): 判定报文长度"]
        G --> H["协议 codec.decode() → 解帧"]
        H --> I["内容 codec.decode() → Lua table"]
    end

    subgraph 独立工具
        J["codec.guid_* / hash_code / hashkey"]
        K["codec.bitset / hex_encode / url_encode / xor_byte"]
    end
```

关键设计点：

1. **codec 链**：`set_codec()` 把 codec 串起来（如 `wsscodec` 内部持有下层 codec，`httpdcodec` 通过 `set_content_codec` 持有内容 codec），socket 只与最外层交互。
2. **load_packet 判帧**：每个协议 codec 用 `load_packet()` 检查是否收到一个完整报文（返回长度 / 0 未到齐 / -1 错误），驱动层据此从缓冲切包。
3. **线程级缓冲**：协议 cookie 通过 `get_buff()` 取线程级 `luabuf`，避免频繁分配。
4. **初始化**：`luaopen_lcodec` 先 `init_huffman_tree()`（HTTP2 HPACK）与 `init_static_headers()`，再注册库。

### 1.2 协议 codec 分类

| 工厂函数 | 协议 | 角色 | 底层类 |
| --- | --- | --- | --- |
| `httpccodec()` | HTTP/1.x | 客户端 | `httpccodec` |
| `httpdcodec()` | HTTP/1.x | 服务端 | `httpdcodec` |
| `http2ccodec()` | HTTP/2 | 客户端 | `http2codec<h2c_stream>` |
| `http2dcodec()` | HTTP/2 | 服务端 | `http2codec<h2d_stream>` |
| `grpcccodec()` | gRPC | 客户端 | `http2codec<grpcc_stream>` |
| `wsscodec(codec, mask)` | WebSocket | 客户端 / 服务端 | `wsscodec` |
| `rediscodec(codec)` | Redis RESP | 客户端 | `rdscodec` |
| `mysqlcodec(session_id)` | MySQL | 客户端 | `mysqlscodec` |
| `pgsqlcodec()` | PostgreSQL | 客户端 | `pgsqlscodec` |

`set_content_codec(base, type, content_type, content_encoding)`：给 HTTP 系 codec 按 content-type（如 `"application/json"`）挂内容 codec、按 content-encoding 挂压缩 codec。

### 1.3 GUID

`guid_new(group, index)` 生成一个 64 位 ID，位布局含时间戳、group、index 等字段。相关函数：

| 函数 | 说明 |
| --- | --- |
| `guid_new(group, index)` | 生成 GUID（数字） |
| `guid_string(group, index)` / `guid_hex(group, index)` | 生成字符串形式的 GUID |
| `guid_tostring(guid)` / `guid_tohex(guid)` / `guid_tobin(guid)` | GUID 转字符串 / hex / 二进制 |
| `string_toguid(s)` / `hex_toguid(s)` | 字符串 / hex 转回 GUID |
| `guid_encode(...)` / `guid_decode(s)` | 编码 / 解码（可带压缩） |
| `guid_group(guid)` / `guid_index(guid)` / `guid_time(guid)` | 提取分组 / 序号 / 时间字段 |
| `guid_source(guid)` | 返回 `group, index` |

测试验证：`guid_group(guid_string(5, 512)) == 5`、`guid_index(guid) == 512`、`guid_encode/decode` 往返、`guid_source` 解析。

### 1.4 位集与工具

`bitset`（`bitset.h`）是一组位操作，容量测试用 16 位（默认 `tostring()` 输出 16 个 0/1）：

| 方法 | 说明 |
| --- | --- |
| `get(pos)` / `set(pos, bool)` / `flip(pos)` / `reset(pos)` | 读 / 写 / 翻转 / 清位（1-based） |
| `check(pos)` | 判断**前 pos 位是否全为 1**（测试语义，非"第 pos 位"） |
| `load(str)` / `loadhex(str)` / `loadbin(str)` | 从 `"101"` / hex / 二进制串加载 |
| `hex()` / `binary()` / `tostring(bool)` | 导出 hex / 二进制 / 可读位串 |

工具函数：

- `hash_code(value, mod)`：哈希，可带取模（返回 `[0, mod)`）。
- `hashkey(key, mod)`：字符串哈希键。
- `hex_encode(s[, external])` / `hex_decode(s)`：hex 编解码。
- `url_encode(s)` / `url_decode(s)`：URL 编解码。
- `xor_byte(s1, s2)`：按字节异或，`s2` 不得短于 `s1`。
- `randomkey(size[, hex])`：随机字节串（默认 12 字节），`hex=true` 返回 hex。

> `hex_encode` 等返回复用静态缓冲，连续调用会互相覆盖，取一次结果即用。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/lcodec/src/lcodec.cpp
namespace lcodec {
    int open_lcodec(lua_State* L);
}
extern "C" LUALIB_API int luaopen_lcodec(lua_State* L);  // init_huffman_tree + init_static_headers
```

`open_lcodec()` 注册全部函数、3 组枚举（`pgsql_type_f`、`auth_type_t`、`h2_frame_type`）与 `bitset` 类，`register_lib("codec", ...)` 设为全局。`script/kernel.lua` 中 `require("lcodec")` 加载。

#### 2.1.2 枚举

| 枚举表 | 用途 |
| --- | --- |
| `codec.pgsql_type_f` | PostgreSQL 帧类型：`BIND`、`SYNC`、`QUERY`、`PARSE`、`EXECUTE`、`PASSWORD` 等 |
| `codec.auth_type_t` | 认证类型：`OK`、`MD5`、`SASL`、`CLEARTEXT`、`SASL_CONTINUE` 等 |
| `codec.h2_frame_type` | HTTP/2 帧类型：`DATA`、`PING`、`HEADES`、`SETTINGS`、`GOAWAY`、`WINDOW_UPDATE` 等 |

### 2.2 Lua 层 API

#### 2.2.1 协议 codec 工厂

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `codec.httpccodec()` | 无 | codec | HTTP 客户端 codec |
| `codec.httpdcodec()` | 无 | codec | HTTP 服务端 codec |
| `codec.http2ccodec()` / `http2dcodec()` | 无 | codec | HTTP/2 客户端 / 服务端 |
| `codec.grpcccodec()` | 无 | codec | gRPC 客户端 |
| `codec.wsscodec(codec, mask)` | 下层 codec；是否掩码 | codec | WebSocket codec |
| `codec.rediscodec(codec)` | 下层 codec | codec | Redis RESP codec |
| `codec.mysqlcodec(session_id)` | 会话 ID | codec | MySQL codec |
| `codec.pgsqlcodec()` | 无 | codec | PostgreSQL codec |
| `codec.set_content_codec(base, type, content, encoding)` | HTTP codec；类型串；内容 codec；压缩 codec | 无 | 挂载内容 / 压缩 codec |

#### 2.2.2 GUID / 哈希

见 §1.3 表格与 §1.4 工具函数说明。

#### 2.2.3 bitset 对象

见 §1.4 位集方法表。

---

## 3. 用法

### 3.1 GUID 与哈希

`script/feature/chain.lua` / `queue/mongo_mq.lua` 用 `codec.guid_new` 生成链路 / 消息 ID：

```lua
local new_guid = codec.guid_new
local gid = new_guid(5, 512)              -- group=5, index=512
local group, index = codec.guid_source(gid)  -- 5, 512
local s = codec.guid_tostring(gid)        -- 字符串形式

local slot = codec.hash_code("user_key", 100)  -- [0,100)
```

### 3.2 Hex / 位集

`server/test/codec/codec_test.lua` 的用法：

```lua
local hexab = codec.hex_encode("AB")      -- "4142"（复用缓冲，立即用）
local bs = codec.bitset()
bs:set(1, true)
bs:set(2, true)
local ok = bs:check(2)                    -- 前 2 位全为 1 → true
bs:flip(3)
local bits = bs:tostring(true)            -- 完整位串
local copy = codec.bitset()
copy:loadbin(bs:binary())                 -- 二进制往返
copy:loadhex(bs:hex())                    -- hex 往返
```

> bitset 方法用冒号调用，索引从 1 开始；`check(pos)` 语义是"前 pos 位全为 1"。

### 3.3 Redis / MySQL / PostgreSQL 驱动

```lua
-- script/driver/redis.lua
local rediscodec = codec.rediscodec
socket:set_codec(rediscodec(self.jcodec))   -- RESP + JSON codec 串联

-- script/driver/mysql.lua
local mysqlcodec = codec.mysqlcodec
socket:set_codec(mysqlcodec(session_id))

-- script/driver/pgsql.lua
local pgsqlcodec = codec.pgsqlcodec
socket:set_codec(pgsqlcodec())
```

### 3.4 HTTP / WebSocket / gRPC

```lua
-- HTTP 服务端：挂 JSON 作为 content codec
local httpdcodec = codec.httpdcodec
local content_codec = codec.set_content_codec
local hdcodec = httpdcodec()
content_codec(hdcodec, "application/json", jsoncodec(), nil)
socket:set_codec(hdcodec)

-- WebSocket：wsscodec 包住 http codec
local wss = codec.wsscodec(httpccodec(), true)

-- gRPC：作为 HTTP2 内容 codec
socket:set_content_codec("application/grpc", codec.grpcccodec())
```

### 3.5 注意事项

1. **`codec` 由 kernel.lua 加载**：C 库名 `lcodec`，全局表名 `codec`，业务无需再 `require`。
2. **codec 链顺序**：外层协议 codec 持有内层 codec（`set_codec` / `set_content_codec`），顺序错误会导致解析失败。
3. **bitset 索引 1-based 且冒号调用**：`bs:set(1, true)`；`check(pos)` 是前缀检查，不是取位。
4. **复用缓冲**：`hex_encode` 等返回值用静态 / 线程缓冲，连续调用会覆盖，立即使用。
5. **`wsscodec` 的 mask 参数**：客户端通常 `mask=true`，服务端 `false`。
6. **`mysqlcodec` 需 session_id**：用于 MySQL 认证握手关联。
7. **GUID 字段位数有限**：group / index 是 32 位参数，超范围会截断；`guid_time` 提取时间戳字段。
8. **测试参考**：`server/test/codec/codec_test.lua` 覆盖哈希、GUID、hex、bitset。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/lcodec/src/lcodec.cpp` | `codec` 库注册入口、各协议 codec 工厂、GUID / 哈希 / 工具函数、枚举 |
| `extend/lcodec/src/http.h`、`http2.h`、`hpack.h` | HTTP/1.x、HTTP/2、HPACK 编解码 |
| `extend/lcodec/src/websocket.h`、`redis.h`、`mysql.h`、`pgsql.h` | WS / Redis / MySQL / PG 协议 codec |
| `extend/lcodec/src/guid.h`、`hash.h`、`bitset.h`、`url.h` | GUID、哈希、位集、URL 编码 |
| `extend/luakit/include/lua_codec.h` | `codec_base` 抽象与缓冲管理 |
| `script/kernel.lua` | `require("lcodec")` 加载库 |
| `script/driver/{redis,mysql,pgsql}.lua` | 数据库驱动挂载 codec |
| `script/network/{http,ws,grpc}_*.lua` | HTTP / WS / gRPC 网络层挂载 content codec |
| `server/test/codec/codec_test.lua` | GUID / 哈希 / hex / bitset 测试用例 |

**调用链速查**

```text
require("lcodec") → codec 全局表

协议 codec（挂在 socket 上）:
  socket:set_codec(codec.httpccodec() / wsscodec(...) / rediscodec(...) / ...)
      └─ codec_base.load_packet() → 判帧
      └─ codec_base.encode()/decode() → 协议解析 → 内容 codec → Lua table

工具:
  codec.guid_new/group/index/time/source → 64位 ID
  codec.hash_code/hashkey → 哈希（可取模）
  codec.bitset() → get/set/flip/reset/check/load/hex/binary/tostring
  codec.hex_encode/decode / url_encode/decode / xor_byte / randomkey
```
