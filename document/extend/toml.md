# TOML 配置（TOML）

`toml` 是 Quanta 引擎的 TOML 编解码扩展库，服务于结构化配置文件的读写：TOML 以"键值对 + 表 + 数组"表达配置，比 JSON 更贴近手写配置，常用于服务与工具配置。库内部基于 **toml11**（单文件 C++ 库），导出为全局表 `toml`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/ltoml/src/ltoml.cpp` | 注册 `toml` 库，导出 `decode` / `encode` / `open` / `save` |
| C++ 第三方库 | `extend/ltoml/src/toml.hpp` | toml11 解析、值模型与序列化 |
| C++ 基础层 | `extend/luakit/include/lua_extend.h` | `lua_push_autonum()` 纯整数字符串转 Lua number |
| Lua 测试 | `server/test/config/toml_test.lua` | 标量 / 嵌套表 / 数组解码、往返编码、文件读写、非法输入 |

---

## 1. 原理

### 1.1 整体链路

TOML 的 table 天然对应 Lua 表，array 对应 Lua 数组。`decode` 递归把 toml11 节点转成 Lua 值，`encode` 反向把 Lua 表转成 `toml::table` 再序列化。

```mermaid
flowchart LR
    subgraph 解码 decode / open
        A["TOML 文本 / 文件"] --> B["toml::parse / parse_file"]
        B --> C["toml::table"]
        C --> D["decode_table() 递归"]
        D --> E{"节点类型"}
        E -->|table| F["Lua table (key→value)"]
        E -->|array| G["Lua table (1..n)"]
        E -->|bool/int/float/string| H["对应 Lua 标量"]
        E -->|日期等其他| I["tostring → string"]
    end

    subgraph 编码 encode / save
        J["Lua table"] --> K["encode_table() 递归"]
        K --> L{"值类型"}
        L -->|table| M["is_lua_array? → array / table"]
        L -->|bool/int/number/string| N["toml::value<T>"]
        L -->|其他| O["luaL_error: unsuppert lua type"]
        M --> P["toml::table → 序列化 → 文本 / 文件"]
        N --> P
    end
```

关键设计点：

1. **表 / 数组同构**：TOML table ↔ Lua table，TOML array ↔ Lua 数组（1-based），转换直观。
2. **键自动数字识别**：`decode_table` 用 `lua_push_autonum()` 处理 key，**纯整数 key 转成 Lua number**；`encode_key` 接受 string / number。
3. **严格类型**：编码只支持 boolean / string / number / table，其他类型抛 `"unsuppert lua type"`。
4. **动态加载**：`toml` 未列入静态注册，需 `require("ltoml")`。

### 1.2 类型映射

`decode_node()` / `encode_table()`（`ltoml.cpp`）的类型对应关系：

| TOML 类型 | Lua 类型 | 编码细节 |
| --- | --- | --- |
| `boolean` | `boolean` | `toml::value<bool>` |
| `integer` | `integer` | `lua_isinteger` → `toml::value<int64_t>` |
| `floating_point` | `number` | 浮点 `lua_tonumber` |
| `string` | `string` | 保留长度，`lua_pushlstring` |
| `table` | `table`（字典） | 递归 `encode_table` |
| `array` | `table`（数组，1-based） | 递归 `encode_array` |
| 日期 / 时间等其他 | `string` | 解码时 `stringstream << node` 转字符串 |

> **编码注意**：源码中 `encode_array` / `encode_table` 对**浮点数的处理有瑕疵**——`lua_isinteger` 为 false 时仍用 `toml::value<int64_t>(lua_tonumber(L, -1))` 写入，即浮点会被**截断为整数**（如 `3.5` → `3`）。编码含小数的配置前请留意这一行为，或改用其他格式。

### 1.3 键与数组约定

- `encode_key()` 只接受 `string` / `number`，其他 key 类型抛 `"unsuppert lua type"`；数字 key 通过 `lua_tostring` 转成字符串 key。
- 数组判定用 `is_lua_array()`：连续整数 key 且无空洞的 table 编码为 TOML array，否则编码为 table。
- 解码时数组用 `lua_rawseti` 按 1..n 填入，table 用 `lua_settable` 按键填入。

### 1.4 错误处理

`decode_toml` / `open_toml` 用 `try / catch (const toml::parse_error&)` 捕获解析错误，`luaL_error(L, "%s", err.what())` 转成 Lua error。因此解析失败会**抛异常**（而不是返回 `nil`），业务侧应使用 `pcall` 包裹：

```lua
local ok, result = pcall(toml.decode, untrusted_text)
```

空字符串是合法 TOML（空文档），会返回空表；测试用例对此只要求"不崩溃"。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/ltoml/src/ltoml.cpp
namespace ltoml {
    inline int decode_toml(lua_State* L, string_view doc);
    inline int encode_toml(lua_State* L);
    inline int open_toml(lua_State* L, const char* tomlfile);
    static int save_toml(lua_State* L, const char* tomlfile);
    int open_ltoml(lua_State* L);
}
extern "C" LUALIB_API int luaopen_ltoml(lua_State* L);
```

- `decode_toml` / `open_toml`：解析错误经 `luaL_error` 抛 Lua error。
- `save_toml`：`ofstream` 写文件后压入 `true`。
- `open_ltoml()` 创建 `toml` 表并 `register_lib("toml", ...)`。
- **未在 `dynmic.cpp` 中静态注册**，需 `require("ltoml")`。

#### 2.1.2 核心递归函数

| 函数 | 方向 | 说明 |
| --- | --- | --- |
| `decode_node` | TOML → Lua | 按节点类型分派到 table / array / 标量 |
| `decode_table` | TOML → Lua | key 经 `lua_push_autonum`，值递归解码 |
| `decode_array` | TOML → Lua | 1-based 填入 Lua 数组 |
| `encode_table` | Lua → TOML | 遍历 Lua 表，`encode_key` + 值类型分派 |
| `encode_array` | Lua → TOML | `1..rawlen` 遍历，支持嵌套 table / array |

### 2.2 Lua 层 API

#### 2.2.1 `toml` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `toml.decode(text)` | TOML 字符串 | table | 解析文本；失败抛 error（用 `pcall` 包裹） |
| `toml.encode(tbl)` | Lua table | TOML 字符串 | 编码；浮点会截断为整数，见 §1.2 |
| `toml.open(path)` | 文件路径 | table | 解析文件；失败抛 error |
| `toml.save(path, tbl)` | 路径；Lua table | `true` | 写文件 |

---

## 3. 用法

### 3.1 解码

```lua
require("ltoml")

local TOML = [[
title = "demo"
count = 42
enabled = true

[owner]
name = "tom"
age = 30

[db]
ports = [1, 2, 3]
]]

local t = toml.decode(TOML)
log_info("{}", t.title)             -- demo
log_info("{}", t.owner.name)        -- tom
log_info("{}", t.db.ports[2])       -- 2
```

### 3.2 编码与文件读写

```lua
local text = toml.encode(t)         -- TOML 字符串
toml.save("./data.toml", t)
local loaded = toml.open("./data.toml")
log_info("{}", loaded.owner.age)    -- 30
```

> 需要保留小数时，注意 `encode` 会把浮点截断为整数；此类数据建议用 json 库持久化。

### 3.3 非法输入处理

```lua
local ok, result = pcall(toml.decode, untrusted_text)
if not ok then
    log_warn("invalid toml: {}", result)
    return
end
```

`decode` / `open` 对未闭合表、缺值、非法 key、重复 key、非法日期等输入抛 error；空文档合法返回空表。

### 3.4 注意事项

1. **先 `require("ltoml")`**：C 库名是 `ltoml`，注册后 Lua 全局表名是 `toml`。
2. **解析失败抛异常**：用 `pcall` 包裹 `decode` / `open`，错误信息是 toml11 的 `parse_error::what()`。
3. **浮点编码会截断为整数**：`encode` 把非整数 number 用 `int64_t` 写入，小数丢失；此为源码行为，需保留精度请改用其他格式。
4. **纯整数 key / 值自动转 number**：`decode` 用 `lua_push_autonum`，数字形式的 key 与字符串值会转成 Lua number。
5. **编码类型受限**：只支持 boolean / string / number / table；nil、function、userdata 会抛 `"unsuppert lua type"`（`nil` 值会使 `lua_type` 落到 default 分支）。
6. **数组判定依赖 `is_lua_array`**：连续整数 key 的 table 编码为 TOML array，否则为 table。
7. **TOML 日期转字符串**：日期 / 时间类型解码后是 string，不是 Lua 时间值。
8. **测试参考**：`server/test/config/toml_test.lua` 覆盖标量、嵌套表、数组、往返编码、文件读写与非法输入。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/ltoml/src/ltoml.cpp` | `toml` 库注册入口；`decode` / `encode` / `open` / `save` 与递归转换 |
| `extend/ltoml/src/toml.hpp` | toml11 第三方库（解析、值模型、序列化） |
| `extend/ltoml/ltoml.lmak`、`ltoml.mak`、`ltoml.vcxproj` | toml 模块构建配置 |
| `extend/luakit/include/lua_extend.h` | `lua_push_autonum()` 数字字符串自动转换 |
| `server/test/config/toml_test.lua` | TOML 编解码功能测试用例 |

**调用链速查**

```text
require("ltoml")
  └─ toml.decode(text) → decode_toml() → toml::parse()
      └─ decode_table() / decode_array() / decode_node()

  toml.encode(tbl) → encode_toml() → encode_table() / encode_array()
      └─ toml::table → stringstream → Lua string

  toml.save(path, tbl) → save_toml() → ofstream
  toml.open(path) → open_toml() → toml::parse_file()
```
