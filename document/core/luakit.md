# Lua 工具库（Luakit）

`luakit` 是 Quanta 引擎的 C++ 头文件工具库，为所有扩展库提供统一的 **Lua ↔ C++ 桥接层**：`kit_state`（Lua 状态封装）、`codec_base`（编解码抽象）、`luabuf` / `slice`（缓冲与切片）、`lua_table` / `reference`（表与引用）、类型别名与时间 / 字符串工具。它既是 C++ 侧的开发基座，也向 Lua 导出 `luakit` 全局表（`next_id`、`encode`、`decode`、`luacodec`）并扩展标准库（`string.split`、`table.deepcopy` 等）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| 状态封装 | `include/lua_kit.h` | `kit_state`：Lua VM 管理、库注册、函数调用、类 / 枚举绑定 |
| 编解码抽象 | `include/lua_codec.h` | `codec_base` / `luacodec`、`encode_slice` / `decode_slice`、serialize 系列 |
| 缓冲与切片 | `include/lua_buff.h`、`lua_slice.h` | `luabuf`（可复用缓冲）、`slice`（只读视图，支持 peek / pop） |
| 类型与工具 | `include/lua_base.h`、`lua_extend.h`、`lua_table.h`、`lua_time.h` 等 | 类型别名、辅助函数、表操作、时间函数 |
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
3. **全局对象绑定**：`new_class<T>(...)` 用 `lua_wrap_class` 把 C++ 类方法 / 属性绑成 Lua 对象；`new_enum` 创建枚举表。这也是前几篇文档中"C++ 对象方法用点号调用"的来源——绑定方法是静态式的，对象由闭包捕获。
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
| `luakit` | `luacodec()`、`next_id()`、`next_id16()`、`next_id64()`、`encode(...)`、`decode(...)` |
| `string` | `split`、`title`、`untitle`、`starts_with`、`ends_with`、`serialize`、`unserialize` |
| `table` | `copy`、`size`、`keys`、`vals`、`join`、`kvals`、`clean`、`erase`、`slice`、`indexof`、`pushback`、`deepcopy`、`is_array` |
| `os` | `setenv` |

`slice` C++ 类导出属性方法 `size` / `recv` / `peek` / `string`。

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

#### 2.1.2 `codec_base` / `luabuf` / `slice`

见 §1.2 / §1.3。核心类型别名（`lua_base.h`）：`cpchar` = `const char*`、`upchar` = `unsigned char*`、`sstring` = `std::string`、`vstring` = `std::string_view`。

### 2.2 Lua 层 API

#### 2.2.1 `luakit` 全局表

| 函数 | 返回 | 说明 |
| --- | --- | --- |
| `luakit.luacodec()` | codec 对象 | Lua 原生序列化格式的 codec |
| `luakit.next_id()` / `next_id16()` / `next_id64()` | `number` | 递增 ID（跳过 0） |
| `luakit.encode(...)` | 字符串 | 把参数序列化成 luakit 格式 |
| `luakit.decode(bytes)` | 多个值 | 反序列化 |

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
```

### 3.4 codec 在扩展库中的使用

前几篇文档中的 `set_codec(jsoncodec())` / `luakit.luacodec()` 都返回 `codec_base` 对象，由各驱动的 socket / driver 挂载：

```lua
-- lmdb 用 luacodec 存 table
driver.set_codec(luakit.luacodec())
-- sqlite / redis 用 jsoncodec
driver.set_codec(json.jsoncodec())
```

### 3.5 注意事项

1. **luakit 是头文件库**：没有独立 Lua 模块，随每个 `kit_state` 初始化注入；不能单独 `require("luakit")`。
2. **`luakit` 全局表 vs `luakit` C++ 命名空间**：Lua 侧是全局表名，C++ 侧是命名空间 `luakit::`。
3. **对象方法点号调用**：`new_class` 绑定的 C++ 方法在 Lua 用点号调用（如 `book.get_cell_value(...)`），用冒号会多传 self 导致错位。
4. **`luakit.encode` 是自定义格式**：不是 JSON / protobuf，与 `json.encode` 不互通；跨系统用 json / protobuf。
5. **缓冲复用**：`get_buff()` 返回线程级 `luabuf`，编解码结果字符串应及时使用或拷贝。
6. **`next_id` 跳过 0**：0 通常用作"无效 ID"哨兵；有 `next_id16` / `next_id64` 变体。
7. **库加载钩子**：`lib_hooker` 用于观察库加载（lprofile 用它记录 C 函数名），业务一般不用。
8. **测试参考**：`server/test/basic/luakit_test.lua` 覆盖 luakit 工具函数（serialize / 表操作等）。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/luakit/include/lua_kit.h` | `kit_state`、库注册、Lua 全局表导出、标准库扩展 |
| `extend/luakit/include/lua_codec.h` | `codec_base` / `luacodec`、serialize / deserialize、`encode_slice` / `decode_slice` |
| `extend/luakit/include/lua_buff.h` | `luabuf` 缓冲实现 |
| `extend/luakit/include/lua_slice.h` | `slice` 只读切片 |
| `extend/luakit/include/lua_base.h`、`lua_stack.h`、`lua_table.h`、`lua_class.h` | 类型别名、栈操作、表绑定、类绑定 |
| `extend/luakit/include/lua_extend.h`、`lua_time.h`、`lua_function.h`、`lua_logger.h`、`lua_reference.h`、`lua_ring.h` | 字符串 / 数字工具、时间、函数调用、日志、引用、环形缓冲 |
| `server/test/basic/luakit_test.lua` | luakit 工具函数测试 |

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
  string.split/title/serialize ...  table.deepcopy/size/is_array ...  os.setenv
```
