# Lua 工具库（Luakit）

`luakit` 是 Quanta 引擎的 C++ 头文件工具库，为所有扩展库提供统一的 **Lua ↔ C++ 桥接层**：`kit_state`（Lua 状态封装）、`codec_base`（编解码抽象）、`luabuf` / `slice`（缓冲与切片）、`lua_table` / `reference`（表与引用）、类型别名与时间 / 字符串工具，并提供 **GUID、哈希、Hex / 随机键通用工具**。它既是 C++ 侧的开发基座，也向 Lua 导出 `luakit` 全局表（`next_id`、`encode`、`decode`、`luacodec`、`guid_*`、`hash_code` 等）并扩展标准库（`string.split`、`table.deepcopy` 等）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| 状态封装 | `include/lua_kit.h` | `kit_state`：Lua VM 管理、库注册、函数调用、类 / 枚举绑定、`luakit` 全局表导出 |
| 编解码抽象 | `include/lua_codec.h` | `codec_base` / `luacodec`、`encode_slice` / `decode_slice`、serialize 系列 |
| 缓冲与切片 | `include/lua_buff.h`、`lua_slice.h` | `luabuf`（可复用缓冲）、`slice`（只读视图，支持 peek / pop） |
| 通用工具 | `include/lua_guid.h`、`lua_hash.h`、`lua_util.h` | GUID 生成 / 解析、哈希、Hex 编解码、随机键 |
| 类型与工具 | `include/lua_base.h`、`lua_extend.h`、`lua_table.h`、`lua_callable.h`、`lua_time.h` 等 | 类型别名、辅助函数、表操作、回调封装、时间函数 |
| Lua 导出 | `kit_state::init_luakit` | `luakit` 全局表 + `string` / `table` / `os` 扩展 |

> `luakit` 是纯头文件库，没有 `src/*.cpp`，也不对应一个可 `require` 的 Lua C 模块；它在每个 `kit_state` 创建时被 `init_luakit()` 注入。

---

## 1. 原理

### 1.1 整体链路

所有 C++ 扩展库都通过 `kit_state` 与 Lua 交互。`kit_state` 封装 `lua_State*`，提供库注册、函数调用、对象绑定；`codec_base` 是所有协议 / 数据 codec 的基类；`luabuf` / `slice` 是跨库复用的内存工具。

```mermaid
flowchart LR
    subgraph kit_state 状态封装
        A["kit_state(L)"] --> B["init_luakit(): 注入 luakit 表与标准库扩展"]
        B --> C["register_lib(name, table) → 全局表 + hooker 通知"]
        B --> D["new_class<T> / new_enum / new_table"]
        B --> E["call / table_call / object_call → Lua 函数"]
    end

    subgraph codec 编解码
        F["codec_base"] --> G["encode(L,index,len) / decode(L) / load_packet()"]
        G --> H["luacodec（Lua 原生 serialize 格式）"]
        F --> I["luabuf（线程级 t_lbuf）"]
    end

    subgraph 内存工具
        J["luabuf: peek_space / hold_place / push_data / pop_space"]
        K["slice: peek / erase / pop / get_slice"]
    end
```

关键设计点：

1. **库注册钩子**：`register_lib()` 把库名记入 `__library_loadeds__` 集合，并通知所有 `lib_hooker`（如 `lprofile` 借此记录 C 函数名）。`add_library_hooker()` 对已加载库补发通知。
2. **两种 kit_state 构造**：`kit_state()` 新建 Lua VM（`luaL_newstate` + `openlibs` + `init_luakit`）；`kit_state(L, initlog)` 包装现有 `lua_State*`。
3. **全局对象绑定**：`new_class<T>(...)` 用 `lua_wrap_class` 把 C++ 类方法 / 属性绑成 Lua 对象；`new_enum` 创建枚举表。实例方法以**共享 C 函数**存于类元表，调用时从第 1 个实参取 self，按 Lua 标准冒号 `a:xxx(...)` 调用（不再每次访问新建闭包）；属性仍走 `__index` / `__newindex` 回调动态读写。
4. **线程级缓冲**：`t_lbuf`（`thread_local luabuf`）由 `get_buff()` 取得，多个库（codec / zip / tls 等）复用它。

### 1.2 codec_base 与序列化

`codec_base`（`lua_codec.h`）定义虚接口：

| 方法 | 说明 |
| --- | --- |
| `encode(L, index, len)` | 把 Lua 值序列编码成字节流 |
| `decode(L)` / `decode(L, data, len)` | 把字节流解回 Lua 值 |
| `load_packet()` | 判定完整报文长度（0 = 未到齐，-1 = 错误） |
| `set_buff` / `set_slice` / `get_buff` | 缓冲与切片管理 |

`luacodec` 是其默认实现，用 luakit 自定义的 serialize 格式（不是 JSON / protobuf）。`encode_slice` / `decode_slice` 把多个 Lua 参数按类型标记（整数 / 浮点 / 字符串 / table / bool）编码，支持嵌套 table。

### 1.3 luabuf 与 slice

- `luabuf`：可增长的字节缓冲，核心方法 `peek_space(n)`（预留 n 字节返回指针）、`hold_place(n)`（占位，返回位置）、`push_data` / `copy`、`pop_space` / `pop_size`、`data` / `head` / `size`、`clean`（清空重用）、`drain`（取出）。
- `slice`：只读视图，核心方法 `peek(n)`（查看 n 字节）、`read<T>()`、`erase(n)`（消费并返回）、`pop`、`get_slice(n)`、`empty`。编解码时 `slice` 从缓冲切出数据，`erase` 推进读指针。

### 1.4 Lua 侧扩展

`init_luakit` 导出 `luakit` 全局表并扩展标准库：

| 表 | 新增函数 |
| --- | --- |
| `luakit` | `luacodec()`、`next_id()`、`next_id16()`、`next_id64()`、`encode(...)`、`decode(...)`、`guid_*`、`string_toguid` / `hex_toguid`、`hash_code`、`hashkey`、`hex_encode` / `hex_decode`、`randomkey` |
| `string` | `split`、`title`、`untitle`、`starts_with`、`ends_with`、`serialize`、`unserialize` |
| `table` | `copy`、`size`、`keys`、`vals`、`join`、`kvals`、`clean`、`erase`、`slice`、`indexof`、`pushback`、`deepcopy`、`is_array` |
| `os` | `setenv` |

`slice` C++ 类导出属性方法 `size` / `recv` / `peek` / `string`。

### 1.5 Lua 回调类型 callable

`lua_callable.h` 提供 `luakit::callable`，用于在 C++ 侧持有 Lua 注册的回调（Lua → C++ 回调注册），替代原先通过 `object_call(obj, "on_xxx", ...)` 按函数名查找 Lua 回调的方式。

- **值语义**：继承 `reference`，registry 引用及拷贝/移动/赋值/析构/判空/`push_stack` 全部由基类提供（拷贝新建独立引用、赋值先释放旧引用，避免 double unref；移动直接转移并置空源）。构造时用 `main_thread(L)` 并记录可调用值（function 或带 `__call` 元方法的 table/userdata）。
- **空回调**：`callable()` 为空，对应 Lua 的 `nil`；读取空回调的属性得到 `nil`，向属性赋 `nil` 即清除回调。`valid()` / `operator bool()` 判空。
- **codec 支持**：调用时通过 `call(codec, efn, ...)` 传入 codec，走 `lua_call_function` 的 codec 重载：先把普通参数压栈，再把 codec 流中解码出的参数追加到 Lua 参数表。
- **零胶水接入现有绑定**：提供 `lua_to_native<callable>` / `native_to_lua<callable>` 特化（nil/非法值宽松转换为空回调，不报错；空回调推 `nil`）。因此类字段属性、方法参数/返回值、`lua_table::set_function` 的 lambda 参数、`kit_state::set/get` 都直接支持 `callable`。
- **可调用对象判定**：`lua_call_function` 的校验为 `lua_is_callable`（function 或带 `__call` 元方法的 table/userdata），`callable` 调用复用同一条 `lua_pcall` + traceback 链路。
- **失败处理**：有效回调调用失败（Lua 报错）时经 `error_fn` 收到带 traceback 的错误串并返回 `false`，不向 C++ 抛异常；空回调不触发调用并返回 `false`（不回调 `error_fn`）。
- **现有使用**：`core/luabus` 的 `lua_socket_node`（`on_connect`/`on_error`/`on_accept`/`on_call_text`/`on_call_pb`/`on_call_rpc`/`on_relay_rpc`）、`extend/laoi` 的 `aoi`（`on_enter`/`on_leave`）、`extend/luakcp` 的 `kcp_socket`（`on_accept`/`on_call`/`on_error`）均把 callable 字段通过 `new_class` 注册为 `set_xxx_callback(callable)` 方法，Lua 侧用 `obj:set_xxx_callback(function(...) ... end)` 设置回调（传 `nil` 清除）。

### 1.6 GUID 与通用工具

`lua_guid.h` / `lua_hash.h` / `lua_util.h` 提供 ID 生成、哈希与编解码工具，由 `init_luakit()` 统一挂到 `luakit` 全局表。

**GUID**：`guid_new(group, index)` 生成 63 位整数 ID（避免负数），位布局自高位到低位为：时间戳 30 位（基准 `2022-10-01 08:00:00`）+ 每 group 独享的序号 13 位 + index 10 位 + group 10 位。`group` / `index` 传 0 时取随机值，非零时按 1023 取模；每秒序号溢出时基准时钟前推，不会重复。

| 函数 | 说明 |
| --- | --- |
| `guid_new(group, index)` | 生成 GUID（number） |
| `guid_string(group, index)` / `guid_hex(group, index)` | 生成十进制 / 16 位十六进制字符串形式的 GUID |
| `guid_tostring(guid)` / `guid_tohex(guid)` / `guid_tobin(guid)` | GUID 转十进制串 / 16 位 hex / 8 字节二进制 |
| `guid_totrace(guid)` | 返回 32 位 hex 与 16 字节二进制两个值（Zipkin trace_id 格式） |
| `string_toguid(s)` / `hex_toguid(s)` | 字符串 / hex 转回 GUID |
| `guid_encode(value)` / `guid_decode(s)` | 62 进制短串编码 / 解码（可省略 value 自动生成） |
| `guid_group(guid)` / `guid_index(guid)` / `guid_time(guid)` / `guid_source(guid)` | 提取分组 / 序号 / 时间 / `group, index` |

**哈希与工具**：

| 函数 | 说明 |
| --- | --- |
| `hash_code(value, mod)` | 数字或字符串哈希，带 `mod` 时返回 `[0, mod)` |
| `hashkey(key, mod)` | 哈希键（仅支持数字或字符串） |
| `hex_encode(s)` / `hex_decode(s)` | Hex 编解码；`hex_encode` 返回复用静态缓冲，连续调用会互相覆盖 |
| `randomkey(size[, hex])` | 随机字节串（默认 12 字节），`hex=true` 返回 hex 串 |

---

## 2. API

### 2.1 C++ API（核心类）

#### 2.1.1 `kit_state`

```cpp
// extend/luakit/include/lua_kit.h
class kit_state {
    kit_state();                                  // 新建 VM
    kit_state(lua_State* L, bool initlog = false); // 包装现有 VM
    int register_lib(sstring lib, lua_table& table);
    template<typename T> void new_class(arg_types... args);
    lua_table new_enum(cpchar name, enum_value... args);
    template<typename... ret, typename... args>
    bool call(cpchar function, error_fn efn, std::tuple<ret&...>&& rets, args...);
    bool table_call(cpchar table, cpchar function, error_fn efn, ...);
    bool run_script(cpchar script, error_fn efn = nullptr);
    void set_path(cpchar field, cpchar path);
    void set_searchers(global_function fn);
};
```

| 方法组 | 说明 |
| --- | --- |
| 库注册 | `register_lib`、`new_class`、`new_enum`、`new_table`、`add_library_hooker` |
| 函数调用 | `call`、`table_call`、`object_call`、`get_function` |
| 脚本执行 | `run_file`、`run_script` |
| 环境 / 路径 | `set` / `get`、`set_env` 相关、`set_path`、`get_path`、`set_searchers` |
| ID 生成 | `next_id<T>()`（跳过 0） |

#### 2.1.2 `callable`

```cpp
// extend/luakit/include/lua_callable.h
class callable : public reference {
    callable() noexcept;                          // 空回调（基类默认构造）
    callable(lua_State* L);                       // 消费栈顶：可调用值 → 引用，nil/非法 → 空
    // 值语义与 valid()/operator bool()/push_stack() 均由 reference 提供
    template <typename... Args> bool call(error_fn efn, Args&&... args);                      // 无返回值
    template <typename... Args> bool call(codec_base* codec, error_fn efn, Args&&... args);    // 带 codec 无返回值
    template <typename... Rets, typename... Args>
    bool call(error_fn efn, std::tuple<Rets&...>&& rets, Args&&... args);                     // 单/多返回值
    template <typename... Rets, typename... Args>
    bool call(codec_base* codec, error_fn efn, std::tuple<Rets&...>&& rets, Args&&... args);   // 带 codec 多返回值
};
```

| 方法 | 说明 |
| --- | --- |
| `call(efn, args...)` | 无返回值调用；有效回调走 `lua_pcall` + traceback，Lua 报错经 `error_fn` 传出并返回 `false` |
| `call(efn, std::tie(a, b), args...)` | 单/多返回值调用，用法同 `kit_state::call`；返回是否成功 |
| `call(codec, efn, ...)` | 带 codec 调用：codec 解出的参数追加到 Lua 参数表 |
| `valid()` / `operator bool()` | 是否持有有效回调 |
| `push_stack()` | 把回调推回所属 Lua 栈（空返回 0）；`native_to_lua<callable>` 对空回调推 `nil` |

#### 2.1.3 `codec_base` / `luabuf` / `slice`

见 §1.2 / §1.3。核心类型别名（`lua_base.h`）：`cpchar` = `const char*`、`upchar` = `unsigned char*`、`sstring` = `std::string`、`vstring` = `std::string_view`。

### 2.2 Lua 层 API

#### 2.2.1 `luakit` 全局表

| 函数 | 返回 | 说明 |
| --- | --- | --- |
| `luakit.luacodec()` | codec 对象 | Lua 原生序列化格式的 codec |
| `luakit.next_id()` / `next_id16()` / `next_id64()` | `number` | 递增 ID（跳过 0） |
| `luakit.encode(...)` | 字符串 | 把参数序列化成 luakit 格式 |
| `luakit.decode(bytes)` | 多个值 | 反序列化 |
| `luakit.guid_new(group, index)` | `number` | 生成 63 位 GUID（详见 §1.6） |
| `luakit.guid_string` / `guid_hex` | `string` | 生成十进制 / 十六进制 GUID 字符串 |
| `luakit.guid_tostring` / `guid_tohex` / `guid_tobin` / `guid_totrace` | `string`（`totrace` 返回两个值） | GUID 转换为十进制串 / hex / 二进制 / Zipkin trace_id（hex + 二进制） |
| `luakit.string_toguid(s)` / `hex_toguid(s)` | `number` | 字符串 / hex 转回 GUID |
| `luakit.guid_encode(v)` / `guid_decode(s)` | `string` / `number` | 62 进制短串编解码 |
| `luakit.guid_group` / `guid_index` / `guid_time` / `guid_source` | `number`（`source` 返回两个值） | 提取 GUID 字段 |
| `luakit.hash_code(value, mod)` / `hashkey(key, mod)` | `number` | 哈希（可带取模） |
| `luakit.hex_encode(s)` / `hex_decode(s)` | `string` | Hex 编解码 |
| `luakit.randomkey(size[, hex])` | `string` | 随机字节串 / hex 串 |

#### 2.2.2 标准库扩展

见 §1.4 表格。常用：

```lua
local parts = string.split("a,b,c", ",")
local ok = string.starts_with("hello", "he")
local copy = table.deepcopy(src)
local isarr = table.is_array(t)
local n = table.size(t)
```

---

## 3. 用法

### 3.1 C++ 侧注册一个 Lua 库（扩展库通用模式）

```cpp
int open_mylib(lua_State* L) {
    luakit::kit_state kit(L);
    auto tbl = kit.new_table();
    tbl.set_function("do_work", do_work);
    kit.new_class<my_class>("method", &my_class::method);
    return kit.register_lib("mylib", tbl);   // 全局表 mylib
}
```

### 3.2 C++ 侧调用 Lua 函数

```cpp
kit.call("quanta.startup", efn, std::tie());                  // 全局函数
kit.table_call("quanta", "run", efn, std::tie());             // 表方法
kit.object_call(obj, "on_call", efn, &codec, std::tie());     // 对象方法（带 codec）
```

### 3.3 Lua 侧使用工具函数

```lua
local id = luakit.next_id()                  -- 会话 / 请求 ID
local bytes = luakit.encode({ a = 1 }, "hi")
local a, b = luakit.decode(bytes)

local codec = luakit.luacodec()              -- 用于 lmdb 等值序列化
local fields = string.split("a,b,c", ",")
local cloned = table.deepcopy(config)

local gid = luakit.guid_new(5, 512)          -- 链路 / 消息 ID
local hex, bin = luakit.guid_totrace(gid)    -- Zipkin trace_id（32 hex + 16 字节）
local group, index = luakit.guid_source(gid)
local slot = luakit.hash_code("user_key", 100) -- [0,100)
local hexab = luakit.hex_encode("AB")        -- "4142"，复用缓冲，立即取用
local rkey = luakit.randomkey(12, true)      -- 24 位 hex 随机串
```

### 3.4 callable 回调注册（Lua → C++）

```cpp
struct service {
    luakit::callable on_event;                       // 回调作为类成员字段
    void set_event_callback(luakit::callable cb) { on_event = std::move(cb); }
    void emit(int id) {
        on_event.call(nullptr, id);                  // 无返回值调用，空回调/失败返回 false
    }
    int query(int a) {
        error_fn efn = [](vstring err) { LOG_ERROR("callback error: {}", err); };
        int ret = 0;
        (void)on_event.call(efn, std::tie(ret), a);  // 单返回值调用
        return ret;
    }
};

kit.new_class<service>("set_event_callback", &service::set_event_callback,
    "emit", &service::emit, "query", &service::query);
```

```lua
svc:set_event_callback(function(id) print("event", id) end)   -- 函数调用注册回调
svc:emit(7)
svc:set_event_callback(function(a) return a * 2 end)
print(svc:query(7))                                           -- 14
svc:set_event_callback(nil)                                   -- 清除回调
```

带 codec 的回调（如 `lua_socket_node`）：收包后 `on_call_text.call(m_codec, nullptr, slice->size())`，codec 解出的值作为后续参数传给 Lua 回调。

### 3.5 codec 在扩展库中的使用

前几篇文档中的 `set_codec(jsoncodec())` / `luakit.luacodec()` 都返回 `codec_base` 对象，由各驱动的 socket / driver 挂载：

```lua
-- lmdb 用 luacodec 存 table
driver:set_codec(luakit.luacodec())
-- sqlite / redis 用 jsoncodec
driver:set_codec(json.jsoncodec())
```

### 3.6 注意事项

1. **luakit 是头文件库**：没有独立 Lua 模块，随每个 `kit_state` 初始化注入；不能单独 `require("luakit")`。
2. **`luakit` 全局表 vs `luakit` C++ 命名空间**：Lua 侧是全局表名，C++ 侧是命名空间 `luakit::`。
3. **对象方法用冒号调用**：`new_class` 绑定的 C++ 方法以共享 C 函数存于类元表，调用时从第 1 个实参取 self（标准 Lua 冒号模型），因此必须用冒号 `book:get_cell_value(...)`；点号 `book.get_cell_value(...)` 会因缺少 self 报错。方法函数在注册时创建一次、共享于元表，`book.get_cell_value == book.get_cell_value`；`local m = book.get_cell_value; m(book, ...)` 显式传 self 也可用。属性（非函数成员）仍用 `a.field` 读写，不走冒号。
4. **`luakit.encode` 是自定义格式**：不是 JSON / protobuf，与 `json.encode` 不互通；跨系统用 json / protobuf。
5. **缓冲复用**：`get_buff()` 返回线程级 `luabuf`，`hex_encode` 返回复用静态缓冲，连续调用会互相覆盖；编解码与工具函数的结果字符串应及时使用或拷贝。
6. **`next_id` 跳过 0**：0 通常用作"无效 ID"哨兵；有 `next_id16` / `next_id64` 变体。
7. **库加载钩子**：`lib_hooker` 用于观察库加载（lprofile 用它记录 C 函数名），业务一般不用。
8. **测试参考**：`server/test/basic/luakit_test.lua` 覆盖 serialize / 表操作 / GUID / 哈希 / Hex / 随机键等工具函数。
9. **callable 使用约束**：与 Lua VM 同线程使用，不得比 `lua_State` 活得久（`lua_close` 后析构 `unref` 非法）；回调闭包的 upvalue 随引用保活，Lua 侧赋 `nil`（或 C++ 侧赋空 `callable`）才释放；注意 Lua → C++ 对象 → `callable` → Lua 闭包 的引用环。
10. **C API 风格方法的栈索引约定**：`int(T::*)(lua_State*)` / `int(T::*)(lua_State*, args...)` 这类导出方法，self 始终保留在索引 1，业务参数从索引 2 开始。方法内部若直接按固定索引读栈（如 `luaL_optinteger(L, 4)`、`codec->encode(L, 4)`），必须按此约定写索引——arg_types 声明的参数占索引 2..N+1，其后的额外参数/变参数据从 N+2 起。`codec->encode(L, index)` 用 `lua_gettop - index + 1` 计算长度，因此 index 与 gettop 同步 +1 后编码内容不变。
11. **callable 的赋值与 codec**：值语义由 `reference` 提供（拷贝为独立 registry 引用避免 double unref，赋值先释放自身旧引用）；codec 在 `call(codec, efn, ...)` 时按次传入；空回调调用返回 `false` 且不回调 `error_fn`，不抛异常。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/luakit/include/lua_kit.h` | `kit_state`、库注册、Lua 全局表导出、标准库扩展 |
| `extend/luakit/include/lua_codec.h` | `codec_base` / `luacodec`、serialize / deserialize、`encode_slice` / `decode_slice` |
| `extend/luakit/include/lua_buff.h` | `luabuf` 缓冲实现 |
| `extend/luakit/include/lua_slice.h` | `slice` 只读切片 |
| `extend/luakit/include/lua_base.h`、`lua_stack.h`、`lua_table.h`、`lua_class.h` | 类型别名、栈操作、表绑定、类绑定 |
| `extend/luakit/include/lua_callable.h` | `callable`：Lua 回调封装、codec 支持、`lua_to_native` / `native_to_lua` 特化 |
| `extend/luakit/include/lua_extend.h`、`lua_time.h`、`lua_function.h`、`lua_logger.h`、`lua_reference.h`、`lua_ring.h` | 字符串 / 数字工具、时间、函数调用、日志、引用、环形缓冲 |
| `extend/luakit/include/lua_guid.h`、`lua_hash.h`、`lua_util.h` | GUID 生成 / 转换、哈希、Hex 编解码与随机键 |
| `server/test/basic/luakit_test.lua` | luakit 工具函数测试（含 GUID / 哈希 / Hex / randomkey） |

**调用链速查**

```text
kit_state() 创建 → init_luakit() 注入 luakit 表 + 扩展 string/table/os

扩展库注册（各 extend/l* 通用）:
  kit_state(L) → new_table() → set_function/new_class/new_enum
      └─ register_lib(name, table) → 全局表 + 通知 lib_hooker

编解码:
  codec_base.encode/decode/load_packet ← luacodec / 各协议 codec
      └─ luabuf（peek_space/hold_place/push_data） ↔ slice（peek/erase/get_slice）

Lua 工具:
  luakit.next_id / encode / decode / luacodec
  luakit.guid_new/totrace/source/encode ...  hash_code/hashkey / hex_encode/decode / randomkey
  string.split/title/serialize ...  table.deepcopy/size/is_array ...  os.setenv

Lua 回调（Lua → C++）:
  Lua 传 function / 带 __call 的对象 → lua_to_native<callable>（registry 引用）
  C++ 成员 callable 字段/参数被 new_class 自动绑定；callable.call(efn, args...) / call(efn, std::tie(rets), args...) → lua_call_function（含 codec）
```
