# XML 解析（XML）

`xml` 是 Quanta 引擎的 XML 编解码扩展库，服务于配置文件读写、协议数据交换与表格内部 XML 处理（xlsx 的底层也用 pugixml）。库把 XML 节点树映射成 Lua 表：属性放 `__attr`、文本放 `__text`、同名兄弟节点聚合成数组。库内部基于 **pugixml**（单文件 C++ 库），导出为全局表 `xml`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/luaxml/src/luaxml.cpp` | 注册 `xml` 库，导出 `decode` / `encode` / `open` / `save` |
| C++ 第三方库 | `extend/luaxml/src/pugixml.hpp` | XML 解析、DOM 操作与序列化 |
| C++ 基础层 | `extend/luakit/include/lua_extend.h` | `lua_push_autonum()` 纯整数字符串转 Lua number |
| Lua 测试 | `server/test/config/xml_test.lua` | 解码结构、同名节点、`__attr` / `__text`、往返编码、非法输入 |

---

## 1. 原理

### 1.1 整体链路

XML 是树形结构，`decode` 把 DOM 节点递归转成 Lua 表，`encode` 反向把 Lua 表还原成 DOM 并序列化。根节点名作为返回表的 key。

```mermaid
flowchart LR
    subgraph 解码 decode / open
        A["XML 文本 / 文件"] --> B["pugixml::xml_document<br/>load_string / load_file"]
        B --> C["first_child() 取根"]
        C --> D["push_elem2lua() 递归"]
        D --> E{"子节点 / 属性?"}
        E -->|都无| F["叶子: 直接值<br/>lua_push_autonum"]
        E -->|有| G["表: __attr / __text / 子节点"]
        G --> H{"同名子节点多个?"}
        H -->|1 个| I["单值字段"]
        H -->|多个| J["数组字段"]
    end

    subgraph 编码 encode / save
        K["Lua table"] --> L["load_elem4lua() 递归"]
        L --> M["append_child / append_attribute"]
        M --> N["xml_document::save / save_file"]
    end
```

关键设计点：

1. **保留字段约定**：`__attr`（属性表）、`__text`（元素文本）是保留字段名；业务节点应避免使用同名标签。
2. **叶子即标量**：没有子节点且没有属性的元素直接转成标量值（字符串或数字），不再包裹 table——因此 `<name>alice</name>` 解码后是 `r.name == "alice"` 而非 `r.name.__text`。
3. **同名节点聚合**：同一父节点下同名子元素只有 1 个时是单值；≥2 个时聚合成数组。
4. **动态加载**：`xml` 未列入静态注册，需 `require("luaxml")`。

### 1.2 解码映射规则

`push_elem2lua()`（`luaxml.cpp`）的递归规则：

| XML 情形 | Lua 结果 | 示例 |
| --- | --- | --- |
| 无子节点、无属性的元素 | `lua_push_autonum` 标量 | `<name>alice</name>` → `r.name = "alice"` |
| 带文本的元素（且有属性 / 子节点） | table，`__text` 存文本 | `<count>42</count>` → `r.count.__text = 42` |
| 带属性的元素 | table，`__attr` 存属性表 | `<item id="a">` → `item.__attr.id = "a"` |
| 同名子节点 1 个 | 单值字段 | 一个 `<name>` → `r.name = ...` |
| 同名子节点 ≥2 个 | 数组字段 | 两个 `<item>` → `r.item[1]`、`r.item[2]` |
| 根节点 | 结果表的命名 key | `<root>` → `t.root = ...` |

`lua_push_autonum()` 只把**纯整数字符串**转成 Lua number，含小数点（如 `"3.5"`）或带非数字字符的保留为 string：

```lua
-- <count>42</count>  → 42 (number)
-- <score>3.5</score> → "3.5" (string)
-- <ver>1.0</ver>     → "1.0" (string)
```

解码失败时 `decode` / `open` 返回 `nil, "parse xml doc failed!"`（2 个返回值）。

### 1.3 编码映射规则

`load_elem4lua()` 把 Lua 表还原为 DOM：

1. 遍历表，每个 key 作为元素名，值作为元素内容。
2. 遇到 `__attr` 表：逐项 `append_attribute`，支持 string / boolean / number。
3. 遇到 `__text`：写入元素文本，支持 string / boolean / number。
4. 值是 table 且是数组（`is_lua_array`）：数组每项都生成一个同名子元素（还原同名多节点）。
5. 值是 table 且非数组：递归作为子元素。
6. 其余标量值：直接写入节点文本。

`encode_xml` 会在最前面插入 XML 声明，`version` / `encoding` 分别取第 2 / 3 参数（默认 `"1.0"` / `"UTF-8"`）。`save_xml` 用 `format_default | format_indent | format_write_bom` 写出（带缩进与 BOM），其 version / encoding 是**第 3 / 4 参数**（第 2 参数是数据表）。

### 1.4 参数位置差异（易错）

`encode` 与 `save` 的版本 / 编码参数位置不同：

| 函数 | 签名 | version / encoding 位置 |
| --- | --- | --- |
| `xml.encode` | `encode(tbl, version, encoding)` | 第 2、3 参数 |
| `xml.save` | `save(path, tbl, version, encoding)` | 第 3、4 参数（第 2 参数是数据表） |

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/luaxml/src/luaxml.cpp
namespace luaxml {
    static int decode_xml(lua_State* L, cpchar xml);       // parse + 转 Lua
    static int encode_xml(lua_State* L);                   // Lua → XML 字符串
    static int open_xml(lua_State* L, cpchar xmlfile);
    static int save_xml(lua_State* L, cpchar xmlfile);
    int open_luaxml(lua_State* L);
}
extern "C" LUALIB_API int luaopen_luaxml(lua_State* L);
```

- `decode_xml` / `open_xml`：解析失败压入 `nil` + 错误串，返回 2 个值。
- `encode_xml` / `save_xml`：遍历栈上数据表递归建 DOM。
- `open_luaxml()` 创建 `xml` 表并 `register_lib("xml", ...)`。
- **未在 `dynmic.cpp` 中静态注册**，需 `require("luaxml")`。

#### 2.1.2 核心递归函数

| 函数 | 方向 | 说明 |
| --- | --- | --- |
| `push_elem2lua(L, elem)` | XML → Lua | 叶子转标量；有属性 / 子节点转 table，填 `__attr` / `__text` 与子节点 |
| `load_table4lua(L, root)` | Lua → XML | 处理 `__attr` / `__text` 与子节点 |
| `load_elem4lua(L, root)` | Lua → XML | 单个元素；数组值展开为多个同名子元素 |

### 2.2 Lua 层 API

#### 2.2.1 `xml` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `xml.decode(text)` | XML 字符串 | table / `nil, errmsg` | 解析文本；根节点名作 key |
| `xml.open(path)` | 文件路径 | table / `nil, errmsg` | 解析文件，结构同 `decode` |
| `xml.encode(tbl, version, encoding)` | 数据表；版本；编码 | XML 字符串 | 生成带声明的 XML；version / encoding 默认 `1.0` / `UTF-8` |
| `xml.save(path, tbl, version, encoding)` | 路径；数据表；版本；编码 | `true` | 写文件（带缩进 + BOM）；version / encoding 是第 3、4 参数 |

---

## 3. 用法

### 3.1 解码结构

```lua
require("luaxml")

local XML = [[
<root ver="1.0">
  <name>alice</name>
  <count>42</count>
  <score>3.5</score>
  <item id="a">first</item>
  <item id="b">second</item>
</root>
]]

local t = xml.decode(XML)
local r = t.root
log_info("{}", r.__attr.ver)          -- "1.0"（带小数点，保留 string）
log_info("{}", r.name)                -- "alice"（叶子标量）
log_info("{}", r.count)               -- 42（纯整数转 number）
log_info("{}", r.score)               -- "3.5"（小数保留 string）
log_info("{}", r.item[1].__attr.id)   -- "a"（同名节点 → 数组）
log_info("{}", r.item[2])             -- "second"
```

### 3.2 构造并编码

```lua
local data = {
    root = {
        __attr = { ver = "1.0" },
        name = "alice",
        item = {
            { __attr = { id = "a" }, __text = "first" },
            { __attr = { id = "b" }, __text = "second" },
        },
    },
}
local text = xml.encode(data, "1.0", "UTF-8")   -- 带 XML 声明
```

### 3.3 文件读写

```lua
local saved = xml.save("./data.xml", data, "1.0", "UTF-8")
local loaded = xml.open("./data.xml")
log_info("count = {}", loaded.root.count)
```

### 3.4 非法输入处理

```lua
local ok, result, err = pcall(xml.decode, untrusted_text)
if not ok or result == nil then
    log_warn("invalid xml: {}", err)
    return
end
```

`decode` / `open` 对空串、未闭合标签、无根节点、二进制垃圾等输入返回 `nil, errmsg`；用 `pcall` 可同时兜住解析异常。

### 3.5 注意事项

1. **先 `require("luaxml")`**：否则 `xml` 全局表不存在。
2. **叶子直接是标量**：`<name>alice</name>` → `r.name == "alice"`，不是 `r.name.__text`；只有带属性 / 子节点的元素才有 `__text`。
3. **保留字段 `__attr` / `__text`**：不要用它们作业务标签名，否则会被当作属性 / 文本处理。
4. **同名节点聚合规则**：1 个是单值、≥2 个是数组；编码时传数组即可生成多个同名元素。
5. **数字自动转换有限**：只有纯整数串转 number，`"3.5"`、`"1.0"` 仍是 string。
6. **encode / save 参数位置不同**：`encode(tbl, ver, enc)` 对比 `save(path, tbl, ver, enc)`。
7. **save 带 BOM 与缩进**：`save_file(..., "  ", format_default | format_indent | format_write_bom)`，跨系统消费时注意 BOM。
8. **解码返回值有 2 个**：失败返回 `nil, errmsg`，只取第一个会丢错误信息。
9. **测试参考**：`server/test/config/xml_test.lua` 覆盖解码结构、同名节点、往返编码、文件读写与非法输入。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/luaxml/src/luaxml.cpp` | `xml` 库注册入口；`decode` / `encode` / `open` / `save` 与递归转换函数 |
| `extend/luaxml/src/pugixml.hpp` | pugixml 第三方库（DOM 解析与序列化） |
| `extend/luaxml/luaxml.lmak`、`luaxml.mak`、`luaxml.vcxproj` | xml 模块构建配置 |
| `extend/luakit/include/lua_extend.h` | `lua_push_autonum()` 数字字符串自动转换 |
| `extend/luaxlsx/src/excel.h` | xlsx 内部同样使用 pugixml 处理单元格 XML（对照参考） |
| `server/test/config/xml_test.lua` | XML 编解码功能测试用例 |

**调用链速查**

```text
require("luaxml")
  └─ xml.decode(text) → decode_xml() → xml_document::load_string()
      └─ push_elem2lua() → __attr / __text / 同名节点数组

  xml.encode(tbl, ver, enc) → encode_xml()
      └─ load_elem4lua() → append_child / append_attribute → xml_document::save()

  xml.save(path, tbl, ...) → save_xml() → save_file(带 BOM/缩进)
  xml.open(path) → open_xml() → load_file() → push_elem2lua()
```
