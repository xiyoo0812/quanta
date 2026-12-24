# CSV 表格（CSV）

`csv` 是 Quanta 引擎的 CSV 读写扩展库，服务于配置表导出、数据导入与表格转换：既能把 CSV 文本 / 文件解析成 Lua 表，也能把 Lua 表编码成 CSV 文本或写回文件，还提供类似 xlsx 的 `workbook` 只读视图。库内部基于 **rapidcsv**（单文件 C++ 库），导出为全局表 `csv`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/luacsv/src/luacsv.cpp` | 注册 `csv` 库，`decode` / `encode` / `read` / `save` / `open` 及 `workbook` / `csv_file` 类 |
| C++ 表格层 | `extend/luacsv/src/luacsv.h` | `workbook`（行列视图）、`csv_file`（多表容器） |
| C++ 第三方库 | `extend/luacsv/src/rapidcsv.h` | CSV 解析、单元格读写、表头管理 |
| C++ 基础层 | `extend/luakit/include/lua_extend.h` | `lua_push_autonum()` 数字字符串自动转 Lua number |
| Lua 使用层 | `tools/excel2lua/excel2lua.lua` | CSV 配置表的统一读取（与 xlsx 共用 workbook 接口） |
| Lua 测试 | `server/test/config/csv_test.lua` | 解码、按键索引、编码往返、文件读写、workbook 视图 |

---

## 1. 原理

### 1.1 整体链路

CSV 是纯文本表格，第一行为表头。`decode` / `read` 把文本解析为"每行一个 `{列名 = 值}` 的 map"，`encode` / `save` 则反向把 Lua 表写成文本。与 xlsx 类似，`csv` 也提供 `workbook` 视图用于按行列号访问（只读）。

```mermaid
flowchart LR
    subgraph 解码 decode / read
        A["CSV 文本 / 文件"] --> B["rapidcsv::Document"]
        B --> C["GetColumnNames() → 表头"]
        B --> D["GetRow<T>(row) → 每行值"]
        C --> E["decode_document()"]
        D --> E
        E --> F{"指定 key 列?"}
        F -->|否| G["数组: rows[i] = {列名=值}"]
        F -->|是| H["map: rows[第N列值] = 行"]
    end

    subgraph 编码 encode / save
        I["Lua table"] --> J["encode_rows()"]
        J --> K{"含对象行?"}
        K -->|是| L["首行取表头 header"]
        K -->|否| M["按数组下标作行"]
        L --> N["rapidcsv::SetCell"]
        M --> N
        N --> O["Document::Save() → CSV 文本 / 文件"]
    end
```

关键设计点：

1. **表头即列名**：解析时第一行为表头，每个数据行以列名为 key 组成 Lua 表；值中的纯数字串会自动转成 Lua number。
2. **可选按键索引**：`decode(str, keycol)` 用第 N 列的值作为结果表的 key，便于按主键查行；不传则返回数组。
3. **编码列序不稳定**：编码对象行时表头来自 `lua_next` 遍历顺序，**列顺序不保证**，因此测试用 key 定位校验而非下标。
4. **动态加载**：`csv` 未列入静态注册，需 `require("luacsv")` 按需加载（同 xlsx）。

### 1.2 解码结果结构

`decode_document()`（`luacsv.cpp`）的组装规则：

- `lua_push_autonum()` 对每个表头和值做转换：**纯整数字符串 → Lua number，其他保留 string**（小数如 `"3.5"` 不会被转成浮点，这与 xlsx 的日期处理不同）。
- 未指定 key 列时：结果外层是数组，`rows[1]`、`rows[2]` 依次为各行 map。
- 指定 key 列（`keycol`，1-based）时：以该列值作 key，`rows[key] = 行 map`，返回的是字典而非数组，`#rows` 不再等于行数。

| 调用 | 结构 | 适用 |
| --- | --- | --- |
| `csv.decode(text)` | `{ {name=..., value=...}, ... }` | 顺序遍历全部行 |
| `csv.decode(text, 1)` | `{ alice = {name=..., value=...}, ... }` | 按第 1 列（name）查行 |

### 1.3 编码规则

`encode_rows()`（`luacsv.cpp`）把 Lua table 转成 Document：

1. 遍历传入表的所有值，只对 `table` 类型行处理。
2. 遇到**第一个非数组行**（即对象 / map 行）时，取其 key 作为表头 `header`，并把表头写进第一行。
3. 每行按如下规则取值：
   - **数组行**：按 `1..rawlen` 顺序取值。
   - **对象行且表头为空**：按 `lua_next` 遍历顺序取值。
   - **对象行且已有表头**：按 `header` 顺序逐列 `lua_getfield` 取值，缺失列会得到 `nil` 并触发 `encode_value()` 报错。
4. 单元格值只接受 `string` / `number`，其他类型抛 `"unsuppert lua type"`。

> 因为表头来自 map 遍历，编码后的列顺序不固定；如需稳定列序，用数组行（每行是值数组）传入。

### 1.4 workbook 视图

`csv.open(path)` 返回 `csv_file`，其 `workbooks()` 给出 `workbook` 列表。该 `workbook` 与 xlsx 的命名 / 接口对齐，方便 `excel2lua` 统一处理：

| 属性 / 方法 | 说明 |
| --- | --- |
| `name` | 文件名去扩展名（`fspath(filename).stem()`），CSV 通常只有一个"表" |
| `last_row` | `GetRowCount() + 1`，**含表头行**（3 行数据 → `last_row = 4`） |
| `last_col` | `GetColumnCount()` |
| `get_cell_value(row, col)` | 1-based；`row == 1` 返回表头名，否则返回对应单元格字符串；越界返回 `nil` |

CSV 的 `workbook` **只读**（无 `set_cell_value`），`csv_file` 也无 `save` 方法——写文件请用 `csv.save(path, rows)`。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/luacsv/src/luacsv.cpp
namespace luacsv {
    inline int decode_csv(lua_State* L, cpchar doc);   // 解析文本
    inline int read_csv(lua_State* L, cpchar csvfile); // 解析文件
    inline int encode_csv(lua_State* L);               // 编码为文本
    static int save_csv(lua_State* L, sstring csvfile);
    static csv_file* open_csv(cpchar filename);
    int open_lcsv(lua_State* L);
}
extern "C" LUALIB_API int luaopen_luacsv(lua_State* L);
```

- 解析失败抛 `"parse csv failed!"`（`decode_csv` / `read_csv` 内部 `catch(...)`）。
- `open_lcsv()` 注册 `workbook`、`csv_file` 类，`register_lib("csv", ...)` 设为全局。
- 与 xlsx 相同，**未在 `dynmic.cpp` 中静态注册**，需 `require("luacsv")`。

#### 2.1.2 核心 C++ 类

```cpp
// luacsv.h
class workbook {
    bool load(cstring& filename);                         // rapidcsv::Document 加载
    int get_cell_value(lua_State* L, uint32_t row, uint32_t col);
    string name;
    uint32_t last_row = 0, last_col = 0;
};

class csv_file {
    bool open(cpchar filename);                 // 加载一个 workbook
    workbook* open_workbook(cpchar name);       // 按 name 查
    const vector<shared_ptr<workbook>>& all_workbooks() const;
};
```

| 类 / 方法 | 说明 |
| --- | --- |
| `workbook::load` | 构造 `rapidcsv::Document`，失败返回 `false`；`name` 取文件 stem |
| `workbook::get_cell_value` | 1-based；第 1 行返回表头，越界压入 0 个值 |
| `csv_file::open` | 打开一个 CSV 文件并加入 `workbooks` |
| `csv_file::open_workbook` | 按 name 查 workbook，未找到返回 `nullptr` |

### 2.2 Lua 层 API

#### 2.2.1 `csv` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `csv.decode(text, keycol)` | CSV 文本；可选 key 列号（1-based） | table | 解析文本；失败抛 error |
| `csv.encode(rows)` | Lua table | CSV 字符串 | 编码为文本 |
| `csv.read(path)` | 文件路径 | table | 解析文件，结构同 `decode`；失败抛 error |
| `csv.save(path, rows)` | 文件路径；Lua table | `true` | 写入文件 |
| `csv.open(path)` | 文件路径 | `csv_file` / `nil` | 打开只读 workbook 视图；失败返回 `nil` |

> `keycol` 省略（默认 0）返回数组；传入 1-based 列号则以该列值作 key 返回字典。

#### 2.2.2 `csv_file` 与 `workbook` 对象

对象方法用**冒号**调用（同 xlsx）。

| 对象 / 方法 | 返回 | 说明 |
| --- | --- | --- |
| `file:workbooks()` | `workbook[]` | 全部 workbook（CSV 通常 1 个） |
| `file:open(name)` | `workbook` / `nil` | 按 name 查 workbook |
| `book.name` | `string` | 文件名（去扩展名） |
| `book.last_row` | `number` | 行数，**含表头** |
| `book.last_col` | `number` | 列数 |
| `book:get_cell_value(row, col)` | `string` / `nil` | 1-based；第 1 行为表头名 |

---

## 3. 用法

### 3.1 解码为数组 / 字典

```lua
require("luacsv")

local CSV = [[
name,value,note
alice,10,first
bob,20,second
]]

local rows = csv.decode(CSV)
log_info("first name = {}", rows[1].name)      -- alice
log_info("value type = {}", type(rows[1].value)) -- number（纯数字自动转）

local keyed = csv.decode(CSV, 1)               -- 以第 1 列 name 作 key
log_info("bob's value = {}", keyed.bob.value)  -- 20
```

### 3.2 编码与文件读写

```lua
local rows = {
    { name = "alice", value = 10 },
    { name = "bob",   value = 20 },
}

local text = csv.encode(rows)                  -- 列顺序不保证
csv.save("./data.csv", rows)
local loaded = csv.read("./data.csv")
log_info("count = {}", #loaded)
```

需要稳定列序时用数组行（表头作为第一行）：

```lua
local stable = {
    { "name", "value" },     -- 表头
    { "alice", 10 },
    { "bob", 20 },
}
local text = csv.encode(stable)
```

### 3.3 workbook 只读视图

```lua
local file = csv.open("./data.csv")
if file then
    local book = file:workbooks()[1]
    log_info("{}: {} rows x {} cols", book.name, book.last_row, book.last_col)
    local header = book:get_cell_value(1, 1)   -- 表头 "name"
    local cell = book:get_cell_value(2, 1)     -- 第 2 行第 1 列
end
```

### 3.4 与 xlsx 统一入口

`excel2lua` 用扩展名分派，xlsx / xlsm 走 `xlsx.open`，csv 走 `csv.open`，两者都暴露 `workbooks()` / `name` / `last_row` / `last_col` / `get_cell_value()`：

```lua
local workbook = load_workbook(ext, filename)  -- 见 xlsx.md §3.3
for _, book in ipairs(workbook:workbooks()) do
    for col = 1, book.last_col do
        local header = book:get_cell_value(4, col)  -- 表头行
    end
end
```

### 3.5 注意事项

1. **先 `require("luacsv")`**：否则 `csv` 全局表不存在。
2. **对象方法用冒号**：`file:workbooks()`、`book:get_cell_value(1, 1)`；属性（`book.name` / `last_row` / `last_col`）用点号。
3. **值只在解码时自动转数字**：`lua_push_autonum` 只把纯整数串转 number，小数仍是 string；编码侧只接受 string / number。
4. **`keycol` 改变返回结构**：传参后返回字典，`#rows` 失效；不传才是数组。
5. **编码列序不稳定**：对象行的表头来自 map 遍历，不要依赖列下标；需稳定顺序时传数组行。
6. **workbook 只读且行含表头**：`last_row` 含表头行，`row == 1` 取到的是表头名；CSV 无 `set_cell_value` / `save` 方法。
7. **越界返回 `nil`**：`get_cell_value` 越界时压入 0 值，使用前判空。
8. **解析失败抛 error**：`decode` / `read` 用 `pcall` 包裹处理不可信文件。
9. **测试参考**：`server/test/config/csv_test.lua` 覆盖解码、按键索引、往返编码、文件读写与 workbook 视图。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/luacsv/src/luacsv.cpp` | `csv` 库注册入口；`decode` / `encode` / `read` / `save` / `open` 与解码 / 编码核心 |
| `extend/luacsv/src/luacsv.h` | `workbook` / `csv_file` 类定义（rapidcsv::Document 封装） |
| `extend/luacsv/src/rapidcsv.h` | CSV 解析 / 生成第三方库 |
| `extend/luacsv/luacsv.lmak`、`luacsv.mak`、`luacsv.vcxproj` | csv 模块构建配置 |
| `extend/luakit/include/lua_extend.h` | `lua_push_autonum()` 数字字符串自动转换 |
| `tools/excel2lua/excel2lua.lua` | `require("luacsv")`、`csv.open()` 的 CSV 配置表读取 |
| `server/test/config/csv_test.lua` | CSV 编解码功能测试用例 |

**调用链速查**

```text
require("luacsv")
  └─ csv.decode(text [, keycol]) → decode_document()
      └─ rapidcsv::Document::GetColumnNames / GetRow
      └─ lua_push_autonum() → 纯数字转 number

  csv.encode(rows) → encode_rows() → rapidcsv::SetCell → Document::Save()

  csv.open(path) → csv_file
      └─ workbook::load() → rapidcsv::Document
      └─ file:workbooks() / book:get_cell_value(r,c)
```
