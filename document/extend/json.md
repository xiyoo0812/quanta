# JSON 编解码（JSON）

JSON 是 Quanta 引擎内外数据交换的通用格式：HTTP / WebSocket 请求体、Redis / 数据库字段、配置文件、RPC 参数、日志序列化等都依赖它。`ljson` 基于高性能库 **yyjson** 实现 Lua table 与 JSON 的双向转换，并额外提供可挂载到网络 / 存储连接的 `jsoncodec`。本文按 **原理 → API → 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/ljson/src/ljson.cpp` | 注册 `json` 库，导出 `encode` / `decode` / `pretty` / `jsoncodec` |
| C++ 编解码层 | `extend/ljson/src/ljson.h` | `yyjson` 封装（DOM 构建、类型映射、内存复用）、`jsoncodec` 适配器 |
| C++ 第三方库 | `extend/ljson/src/yyjson.c`、`yyjson.h` | yyjson 解析 / 生成引擎（单文件 C 库） |
| C++ 基础层 | `extend/luakit/include/lua_codec.h` | `codec_base` 抽象，供 socket / HTTP / DB 驱动挂载 |
| Lua 使用层 | `script/network/*`、`script/driver/*` | 创建 `jsoncodec()` 并挂载到连接，自动完成报文体转换 |

---

## 1. 原理

### 1.1 整体链路

JSON 编解码分两条路径：**直接调用**与 **codec 挂载**。前者用于一次性的 table ↔ 字符串转换；后者把转换器挂到网络 / 存储连接上，由连接层在收发报文时自动调用。

```mermaid
flowchart LR
    subgraph 编码 encode / pretty
        A["Lua table (栈索引 1)"] --> B["encode_one(): 按 lua_type 分派"]
        B -->|LUA_TTABLE| C["table_encode(): is_lua_array 判定"]
        C -->|array| D["array_encode(): 1..rawlen"]
        C -->|object| E["lua_next(): key_encode + encode_one"]
        D --> F["yyjson_mut_doc 构建可变 DOM"]
        E --> F
        F --> G["yyjson_mut_val_write_opts(): 输出字符串"]
        G --> H["push_string(): 压回 Lua 栈"]
    end

    subgraph 解码 decode
        I["JSON 字符串"] --> J["yyjson_read_opts(): 解析为只读 DOM"]
        J --> K["decode_one(): 按 yyjson_get_type 分派"]
        K -->|OBJ| L["table_decode(): 逐个 key/value 入表"]
        K -->|ARR| M["array_decode(): lua_rawseti 入表"]
        L --> N["Lua table"]
        M --> N
    end
```

关键设计点：

1. **DOM 中转**：编码先构建 `yyjson_mut_doc`（可变文档树），再一次性序列化；解码先解析成 `yyjson_doc`（只读文档树），再递归转 Lua。两种方式都不做流式边解析边回调。
2. **线程隔离**：`yyjson` 实例与 `luabuf` 缓冲均为 `thread_local`，编解码过程无锁，各线程独立。
3. **内存归还**：编码结果字符串可选外部字符串模式，由 yyjson 动态分配器持有，Lua GC 时经 `clean()` 回收；`jsoncodec` 复用线程级缓冲区，避免每条报文重复分配。

### 1.2 底层引擎 yyjson

`yyjson` 是一个单文件 C 库（`.c` / `.h` 直接参与构建），以解析速度和低内存占用著称。ljson 在构造时通过 `yyjson_alc_dyn_new()` 创建动态分配器，所有 DOM 与输出字符串都由它分配。

编解码使用的选项（flags）决定了容错边界：

| 方向 | 函数 | flags | 效果 |
| --- | --- | --- | --- |
| 解码 | `yyjson_read_opts` | `ALLOW_BOM` + `ALLOW_INVALID_UNICODE` + `ALLOW_INF_AND_NAN` | 宽松模式：容忍 BOM、非法 Unicode、`Inf` / `NaN`；控制字符类输入也会被接受而非报错 |
| 编码 | `yyjson_mut_val_write_opts` | `ALLOW_INVALID_UNICODE` + `ALLOW_INF_AND_NAN` | 允许输出非法 Unicode 与非有限浮点数，不中断编码 |
| 编码（pretty） | 同上 | 额外叠加 `YYJSON_WRITE_PRETTY` | 输出带缩进和换行的可读格式 |

解析 / 生成失败时抛出 `lua_exception`（携带 yyjson 错误信息），由外层 `luaL_error()` 转成 Lua error；因此业务侧对不可信输入应使用 `pcall` 包裹。

### 1.3 Lua 与 JSON 的类型映射

`encode_one()` 按 `lua_type()` 分派；`decode_one()` 按 `yyjson_get_type()` 分派。

| Lua 类型 | JSON | 编码细节 | 解码细节 |
| --- | --- | --- | --- |
| `nil` | `null` | `yyjson_mut_null` | `null` / `none` → `nil` |
| `boolean` | `true` / `false` | `yyjson_mut_bool` | `yyjson_get_bool` |
| `integer` | 整数 | `lua_isinteger` → `yyjson_mut_sint` | `SINT` / `UINT` → `lua_pushinteger` |
| `number`（浮点） | 实数 | `yyjson_mut_real` | `REAL` → `lua_pushnumber` |
| `string` | 字符串 | `yyjson_mut_strn`，保留长度，可含 `\0` | `lua_pushlstring`，保留长度 |
| `table`（数组） | 数组 | `array_encode()`，按 `1..rawlen` 取值 | `array_decode()`，`lua_rawseti` |
| `table`（对象） | 对象 | `key_encode()`：`string` 原样，`number` 转字符串 | `table_decode()`：key 默认字符串，可转数字 |
| `function` / `userdata` / `thread` | 字符串 | 写入占位串 `"unsupported xxx"`，**不报错** | — |
| 其他 | 字符串 | `"unsupported datatype"` | — |

> 对象 key 只接受 `string` 或 `number`，其余类型会抛 `"json key must is number or string"`。函数 / userdata 等值不会中断编码，而是被替换为说明性字符串——这便于调试，但**不要把依赖这些值的数据当作有效载荷**。

### 1.4 数组与对象的判定

Lua table 没有数组 / 对象之分，ljson 用 `is_lua_array(L, index, emy_as_arr)`（定义于 `lua_extend.h`）判定：

```text
1. 类型必须是 table
2. rawlen == 0 且 emy_as_arr == false → 判为对象（空表编码为 {}）
3. 遍历所有 key：必须是整数且落在 [1, rawlen] 内
4. 遍历到的 key 数量必须等于 rawlen（无空洞）
```

因此：

- `{10, 20, 30}` → JSON 数组 `[10,20,30]`。
- `{name = "a", age = 1}` → JSON 对象。
- `{1, nil, 3}` 这类**有空洞**的 table 会被判为对象，key `"1"` / `"3"` 变成对象键。
- 空 table `{}` 默认编码为 `{}`；`encode` 第 3 个参数或 `jsoncodec()` 第 2 个参数传 `true` 时编码为 `[]`。

### 1.5 数字键的处理

JSON 对象的 key 只能是字符串，但 Lua 常用数字做 key。ljson 提供双向开关：

- **编码**：`key_encode()` 用 `to_string()` 把整数 / 浮点 key 转成字符串。
- **解码**：`lua_push_autonum()`（`lua_extend.h`）用 `std::from_chars` 尝试把 key 解析为整数；成功则压入 `integer`，否则保留字符串。

两处接口的开关语义不同，容易混淆：

| 接口 | 参数位置 | 取值含义 |
| --- | --- | --- |
| `json.decode(str, numkeyable)` | 第 2 参数 | `true`：**启用**数字键转换；默认 `false` 保持字符串 |
| `jsoncodec(numkey, empty_as_arr)` | 第 1 参数 | `true`：**禁用**数字键转换（内部 `set_numkeydisable`）；默认 `false` 即启用转换 |

> 也就是说，直接 `json.decode` 默认把 `"1"` 当字符串；而 `jsoncodec()` 默认把 `"1"` 转成数字 `1`。这个差异源于历史命名，使用时以实际结果为准。

### 1.6 深度限制与容错

- `max_encode_depth = 16`：编码递归超过 16 层抛 `"encode can't pack too depth table"`。
- 解码侧未设置同等深度上限，但非法 / 未闭合输入会被 yyjson 拒绝并抛错（见 `json_test.lua` 中的坏用例集合）。
- 宽松模式意味着部分"看起来非法"的输入（如字符串内控制字符）会被接受；测试只要求这类输入**不崩溃**，不保证被拒绝。
- 异常均以 Lua error 抛出，批量处理不可信数据时应使用 `pcall`。

### 1.7 jsoncodec 与连接层

`jsoncodec` 继承 `codec_base`（`lua_codec.h`），把 JSON 转换适配成连接层统一的编解码接口：

```mermaid
sequenceDiagram
    participant Biz as 业务 Lua 代码
    participant Sock as socket / http / db 驱动
    participant Codec as jsoncodec (codec_base)
    participant Buf as thread_local luabuf
    participant Y as yyjson

    Biz->>Sock: send(table) / set_codec(jsoncodec())
    Sock->>Codec: encode(L, index, &len)
    Codec->>Buf: clean() 复用缓冲
    Codec->>Y: encode_core() 生成 JSON
    Codec->>Buf: push_data() 拷贝结果
    Codec-->>Sock: 返回数据指针 + 长度
    Sock->>Codec: decode(L) / set_slice(slice)
    Codec->>Y: decode_core() 解析
    Y-->>Biz: Lua table
```

`codec_base` 在 `lua_codec.h` 中定义了 `encode` / `decode` / `load_packet` / `set_slice` / `set_buff` 等虚方法；`jsoncodec` 只重写 `encode(L, index, len)` 与 `decode(L)`。网络层调用 `sock:set_codec(jsoncodec())` 后，连接收发 table 时自动走 JSON 序列化，业务代码无需手动 `encode` / `decode`。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/ljson/src/ljson.cpp
namespace ljson {
    int open_ljson(lua_State* L);   // 创建 json 表并注册
}
extern "C" LUALIB_API int luaopen_ljson(lua_State* L);
```

在 `core/quanta/src/dynmic.cpp` 中通过 `luaL_requiref(L, "ljson", luaopen_ljson, 1)` 注册；Lua 侧通过 `require("ljson")` 加载，返回的表名为 `json`（`kit_state.register_lib("json", ljson)`）。注意 **C 库名是 `ljson`，Lua 变量名是 `json`**。

#### 2.1.2 `yyjson` 封装类（`ljson.h`）

```cpp
class yyjson {
    int encode(lua_State* L);          // 等价于 encode_impl(L, 0)
    int pretty(lua_State* L);          // encode_impl(L, YYJSON_WRITE_PRETTY)
    int decode(lua_State* L);          // 读取栈索引 1 的字符串，返回 1 个值

protected:
    int encode_impl(lua_State* L, yyjson_write_flag flag);
    char* encode_core(lua_State* L, yyjson_write_flag flag, bool emy_as_arr,
                      int index, size_t* data_len);
    int decode_core(lua_State* L, char* buf, size_t len, bool numkeyable);
    yyjson_mut_val* encode_one(lua_State* L, yyjson_mut_doc* doc,
                               bool emy_as_arr, int idx, int depth);
    void decode_one(lua_State* L, yyjson_val* val, bool numkeyable);
};
```

| 方法 | 关键参数 | 说明 |
| --- | --- | --- |
| `encode` / `pretty` | 栈索引 1 为待编码值；2 为 `external`（外部字符串）；3 为 `empty_as_arr` | 成功后压入 1 个字符串；`external = true` 时用 yyjson 分配器持有字符串，GC 时由 `clean()` 释放 |
| `decode` | 栈索引 1 为 JSON 字符串；2 为 `numkeyable` | 解析失败抛 Lua error |
| `encode_core` | `flag` 写选项；`emy_as_arr` 空表策略；`index` 栈索引；`data_len` 输出长度 | 返回由分配器持有的字符串指针，调用方负责释放或交给 Lua GC |
| `decode_core` | `buf` / `len` 输入；`numkeyable` 数字键策略 | 解析后压入 1 个值 |

#### 2.1.3 `jsoncodec` 类（`ljson.h`）

```cpp
class jsoncodec : public codec_base {
    virtual uint8_t* encode(lua_State* L, int index, size_t* len) override;
    virtual size_t decode(lua_State* L) override;
    void set_json(yyjson* json);
    void set_empty_as_arr(bool emy_as_arr);
    void set_numkeydisable(bool numkeydisable);
};
```

| 方法 | 说明 |
| --- | --- |
| `encode` | 先 `m_buf->clean()` 复用缓冲，再调用 `encode_core()`（固定 `ALLOW_INVALID_UNICODE`），把结果压入缓冲后释放临时字符串 |
| `decode` | 从 `m_slice` 取数据调用 `decode_core()`；`numkeyable = !m_numkeydisable` |
| `set_empty_as_arr` | 设置空 table 编码为 `[]`（`true`）还是 `{}`（`false`） |
| `set_numkeydisable` | 设置是否**禁用**数字键转换 |

#### 2.1.4 导出给 Lua 的 C 函数

| 函数 | C 签名 / 绑定 | Lua 侧签名 | 说明 |
| --- | --- | --- | --- |
| `json.jsoncodec` | `codec_base* json_codec(bool numkey, bool empty_as_arr)` | `jsoncodec(numkey, empty_as_arr)` | 创建 codec 对象，两个布尔参数均可省略 |
| `json.pretty` | lambda → `yyjson::pretty` | `pretty(value, external, empty_as_arr)` | 格式化输出 |
| `json.encode` | lambda → `yyjson::encode` | `encode(value, external, empty_as_arr)` | 紧凑输出 |
| `json.decode` | lambda → `yyjson::decode` | `decode(str, numkeyable)` | 解析字符串 |

### 2.2 Lua 层 API

#### 2.2.1 `json` 库（`require("ljson")`）

| 函数 | 参数 | 返回值 | 说明 |
| --- | --- | --- | --- |
| `json.encode(value, external, empty_as_arr)` | `value` 任意 Lua 值；`external` 是否用外部字符串（默认 `false`）；`empty_as_arr` 空表是否编码为 `[]`（默认 `false`） | JSON 字符串 | 紧凑编码，最深 16 层 |
| `json.pretty(value, external, empty_as_arr)` | 同上 | 带缩进的 JSON 字符串 | 适合日志 / 调试输出 |
| `json.decode(str, numkeyable)` | `str` JSON 字符串；`numkeyable` 是否把数字字符串 key 转为数字（默认 `false`） | Lua 值 | 解析失败抛 error |
| `json.jsoncodec(numkey, empty_as_arr)` | `numkey` 为 `true` 时**禁用**数字键转换；`empty_as_arr` 空表策略 | codec 对象 | 用于 `sock:set_codec()` |

#### 2.2.2 codec 对象

`jsoncodec()` 返回的对象继承 `codec_base` 的方法，业务中主要用到：

| 方法 | 说明 |
| --- | --- |
| `set_codec(codec)` | 由连接层调用，把子 codec 串入协议栈（如 HTTP body、Redis 协议） |
| `set_buff(buf)` | 由驱动设置共享缓冲区（通常无需手动调用） |
| `set_slice(slice)` | 由连接层设置待解析数据切片 |
| `load_packet()` | 由连接层探测报文长度 |
| `encode(value, ...)` / `decode(...)` | 由连接层在收发时调用，业务侧一般不直接调用 |

典型挂载方式见 §3.5。

---

## 3. 用法

### 3.1 基本编解码

```lua
local json = require("ljson")

local src = {
    name    = "alice",
    age     = 30,
    score   = 3.5,
    active  = true,
    disabled = false,
}
local text = json.encode(src)
-- {"name":"alice","age":30,"score":3.5,"active":true,"disabled":false}

local d = json.decode(text)
log_info("name = {}, age = {}", d.name, d.age)
```

### 3.2 嵌套 table 与数组

```lua
local nested = {
    roles = {
        { id = 1, name = "warrior" },
        { id = 2, name = "mage" },
    },
    cfg = { level = 10, skills = { "a", "b", "c" } },
}
local text = json.encode(nested)
local obj = json.decode(text)
log_info("{} / {}", #obj.roles, obj.roles[2].name)  -- 2 / mage
```

### 3.3 pretty 输出

```lua
local pretty = json.pretty(nested)   -- 多行带缩进
log_info("config: {}", pretty)
local obj = json.decode(pretty)      -- 可直接解析回来
```

### 3.4 空 table 与数字 key

```lua
-- 空 table 默认编码为对象 {}
json.encode({})                 -- "{}"
json.encode({}, false, true)    -- "[]"（empty_as_arr = true）

-- 解码时把数字字符串 key 还原为 Lua 数字
local obj = json.decode('{"1":"a","2":"b"}', true)
log_info(obj[1])                -- "a"
```

### 3.5 挂载 jsoncodec 到连接

网络与存储驱动普遍采用 codec 组合模式：把 `jsoncodec()` 挂到连接上，收发报文时自动完成 table ↔ JSON 转换。

```lua
local json = require("ljson")
local jsoncodec = json.jsoncodec

-- socket 服务：listener 设置后，accept 出的连接自动继承
server_sock:set_codec(jsoncodec())

-- HTTP 服务：作为 content-type codec 挂到 httpdcodec
local httpcodec = require("lcodec").httpdcodec()
lcodec.set_content_codec(httpcodec, "application/json", jsoncodec(), nil)

-- Redis / SQLite 驱动：内部持有 jcodec 处理 string 字段
self.jcodec = jsoncodec()
```

### 3.6 不可信输入的保护

```lua
local ok, obj = pcall(json.decode, external_text)
if not ok then
    log_warn("invalid json: {}", external_text)
    return
end
```

`json.decode` 对空串、截断对象、未闭合数组、尾随逗号、二进制垃圾等输入会抛 error；宽松模式会接受控制字符等非法 Unicode，因此**不要假设 `decode` 成功即数据完全合规**，业务层仍需校验字段。

### 3.7 注意事项

1. **C 库名与 Lua 表名不同**：`require("ljson")` 返回的表习惯命名为 `json`，注册到 Lua 的库名是 `ljson`。
2. **编码深度上限 16**：超过会抛 `"encode can't pack too depth table"`；更深结构需先扁平化。
3. **对象 key 只能是 string / number**：其他类型会抛错；数字 key 编码时会转成字符串。
4. **函数 / userdata 不报错但会变成占位字符串**：`"unsupported function"` / `"unsupported userdata"`，不要把它当作有效数据。
5. **默认宽松解析**：启用 `ALLOW_INVALID_UNICODE` 等选项，控制字符类输入不会报错；安全敏感场景需额外校验。
6. **数字 key 两个方向参数不同**：`json.decode(str, true)` 启用数字 key 还原；`jsoncodec(true, ...)` 的第一个参数表示**禁用**数字 key（语义相反，勿混淆）。
7. **外部字符串需谨慎**：`encode(value, true)` 返回的字符串由 yyjson 分配器持有，适合短生命周期使用；跨协程长期持有建议用默认的拷贝模式。
8. **线程隔离**：`yyjson` 与缓冲区是 `thread_local`，跨线程传递 codec 对象需谨慎。
9. **测试参考**：`server/test/config/json_test.lua` 覆盖基本类型、嵌套、pretty、转义、顶层数组、非法输入等用例。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/ljson/src/ljson.cpp` | `json` 库注册入口；导出 `encode` / `decode` / `pretty` / `jsoncodec` |
| `extend/ljson/src/ljson.h` | `yyjson` 封装类（DOM 构建、类型映射、内存归还）、`jsoncodec` 适配器 |
| `extend/ljson/src/yyjson.c`、`yyjson.h` | yyjson 第三方解析 / 生成引擎 |
| `extend/ljson/ljson.lmak`、`ljson.mak`、`ljson.vcxproj` | json 模块构建配置（lmake / make / MSVC） |
| `extend/luakit/include/lua_codec.h` | `codec_base` 抽象、`luacodec`，供各协议 codec 继承 |
| `extend/luakit/include/lua_extend.h` | `push_string()`、`is_lua_array()`、`lua_push_autonum()` 辅助函数 |
| `core/quanta/src/dynmic.cpp` | 通过 `luaL_requiref(L, "ljson", luaopen_ljson, 1)` 注册库 |
| `script/network/http_client.lua`、`http_server.lua` | HTTP 请求 / 响应体挂载 `jsoncodec()` |
| `script/network/ws_client.lua`、`ws_server.lua` | WebSocket 文本帧挂载 `jsoncodec()` |
| `script/driver/redis.lua` | Redis 驱动使用 `jsoncodec()` 处理字符串字段 |
| `script/driver/sqlite.lua` | SQLite 驱动使用 `jsoncodec()` 处理字符串字段 |
| `server/test/config/json_test.lua` | JSON 编解码功能测试用例 |
| `server/test/network/socket_test.lua` | socket 测试中挂载 `jsoncodec()` 的示例 |

**调用链速查**

```text
直接调用:
  require("ljson")
    └─ json.encode(value)                -- extend/ljson/src/ljson.cpp
        └─ yyjson::encode_one()          -- extend/ljson/src/ljson.h
            └─ yyjson_mut_doc / write_opts -- extend/ljson/src/yyjson.c
    └─ json.decode(str)
        └─ yyjson::decode_core()
            └─ yyjson_read_opts()        -- extend/ljson/src/yyjson.c

codec 挂载:
  sock:set_codec(jsoncodec())
    └─ codec_base::encode()/decode()     -- extend/luakit/include/lua_codec.h
        └─ jsoncodec::encode()/decode()  -- extend/ljson/src/ljson.h
            └─ yyjson::encode_core()/decode_core()
```
