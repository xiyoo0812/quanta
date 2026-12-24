# Excel 表格（XLSX）

`xlsx` 是 Quanta 引擎的 Excel 读写扩展库，主要服务于**配置表导出**（`tools/excel2lua`）与运营数据表格处理：以 `.xlsx` / `.xlsm` 为输入，读取工作簿（workbook）与单元格，也支持修改单元格后另存。库内部用 **miniz** 解压 xlsx（本质是 zip 包），用 **pugixml** 解析其中的 XML，导出为全局表 `xlsx`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/luaxlsx/src/luaxlsx.cpp` | 注册 `xlsx` 库，导出 `open` 及 `excel_file` / `workbook` 类 |
| C++ 解析层 | `extend/luaxlsx/src/excel.h` | xlsx 解包、`workbook` / `cell` 模型、单元格值与格式解析、写回 |
| C++ 第三方库 | `miniz.h`、`pugixml.hpp` | zip 解压 / 压缩、XML 解析与生成 |
| Lua 使用层 | `tools/excel2lua/excel2lua.lua` | 配置表导出：打开工作簿、按行列读单元格、类型转换 |
| Lua 测试 | `server/test/config/xlsx_test.lua` | 打开、属性读取、单元格读写、另存验证 |

---

## 1. 原理

### 1.1 整体链路

xlsx 文件本质是包含若干 XML 的 zip 包。`excel_file::open()` 用 miniz 打开 zip 并按需解压关键 XML 到内存（`xml_document`），再由 `workbook` 把 sheet 的单元格组织成二维 `cells` 数组。读单元格走 `cell::get_value()`，写单元格走 `cell::set_value()`，最后 `save()` 把内存中的 XML 重新打包成 xlsx。

```mermaid
flowchart LR
    A["xlsx.open(file)"] --> B["excel_file::open()<br/>miniz 打开 zip"]
    B --> C["read_rels / read_workbook<br/>解析 sheet 列表"]
    C --> D["read_worksheet → workbook<br/>cells[row][col]"]
    D --> E["read_styles + read_sstrings<br/>格式 / 共享字符串"]

    F["book:get_cell_value(r,c)"] --> G["cell::get_value()"]
    G --> H{"单元格类型 t / fmt"}
    H -->|日期格式| I["Excel 序列号 → Unix 秒"]
    H -->|共享字符串 t=s| J["sharedStrings → string"]
    H -->|普通值| K["string / number"]

    L["book:set_cell_value(r,c,v)"] --> M["cell::set_value()"]
    M --> N["excel_file::save(path)"]
    N --> O["book.save() 重建 sheetData<br/>→ miniz 写 zip"]
```

关键设计点：

1. **整包读入内存**：打开时把所有涉及的文件 / 格式 / 共享字符串解析进内存，后续读单元格不再访问磁盘。
2. **按名访问 sheet**：`excel_file` 持有 `workbooks` 列表，每个 `workbook` 有 `name`（sheet 名）、`last_row`、`last_col`。
3. **类型与格式还原**：单元格的原始类型（`t` 属性）与样式 `numFmtId` 共同决定返回值；日期格式会换算成 Unix 时间戳。
4. **动态加载**：`xlsx` 不在引擎静态注册列表中，需用 `require("luaxlsx")` 按需加载（详见 §2.1）。

### 1.2 单元格类型与日期换算

`cell::get_value()`（`excel.h`）按 `t` 属性与 `fmt_id` 决定返回值：

| 情形 | 返回值 | 说明 |
| --- | --- | --- |
| 日期 / 时间格式（`is_date_ime`） | `integer` | `86400 * (v - 25569) - 28800`，即 Excel 序列号转 Unix 秒并减 8 小时时区 |
| 自定义格式含 `yy` | `integer` | 同上按日期处理 |
| 自定义格式含 `mm:ss` | `number` | `v * 86400`，按天的小数转秒 |
| 其他带格式（`fmt_id > 0`） | `value, fmt_id, fmt_code` | **一次返回 3 个值**：原始值、格式 ID、格式串 |
| 共享字符串（`t="s"`） | `string` | 从 `sharedStrings.xml` 取回 |
| 内联字符串（`<is><t>`） | `string` | inlineStr 形式 |
| 普通值 | `string` | `<v>` 文本原样返回 |
| 空单元格 | 无返回值 | Lua 侧接收为 `nil` |

> 注意带格式的单元格可能返回 **3 个值**，调用 `local value, fmt_id, fmt_code = book:get_cell_value(r, c)` 可完整接收；只取第一个则拿到原始值。日期换算固定减 `28800` 秒（UTC+8），跨时区业务需自行校正。

### 1.3 写入与合并单元格

`workbook::set_cell_value()`（`excel.h`）的写回语义：

- 第 3 个参数为 `nil` 时：清空该单元格（移除子节点），不删除对象。
- 目标单元格不存在时：调用 `extend_cells()` 扩展 `cells` 二维表，新建 `<c r="A1">` 节点。
- 按写入值类型设置 `t` 属性：布尔 → `t="b"`、字符串 → `t="str"`、数字 → 不带 `t`。

合并单元格在读取时由 `merge_cells()` 处理：合并区域内非左上角单元格通过 `cell::merge()` 指向左上角 cell 的 XML 节点（mirror 机制），因此读取任意合并区内的格子都能拿到同一份值；保存时以 mirror 节点为准。

`excel_file::save()` 会遍历所有 workbook 调用 `book.save()` 重建 `sheetData` 与 `dimension`，再把内存中的 XML 写回 zip（压缩级别 5）。

### 1.4 动态加载与调用约定

这是本篇最容易踩坑的地方，请务必注意：

1. **按需 `require`**：`xlsx` 未列入 `core/quanta/src/dynmic.cpp` 的静态注册，业务中需先 `require("luaxlsx")`，再把返回的库表赋给局部变量使用。加载后 Lua 全局表 `xlsx` 也可用（`register_lib("xlsx", ...)`）。
2. **对象方法用冒号调用**：`workbook` / `excel_file` 的绑定方法以共享 C 函数存于类元表，调用时从第 1 个实参取 self（标准 Lua 冒号模型），因此必须用**冒号** `book:get_cell_value(1, 1)`；点号 `book.get_cell_value(1, 1)` 会因缺少 self 报错。属性（`name` / `last_row` / `last_col`）仍用点号读取。
3. **`save` 需显式传 self**：`local f = excel.save; f(excel, path)` 等价于 `excel:save(path)`。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/luaxlsx/src/luaxlsx.cpp
namespace lxlsx {
    static excel_file* open_excel(lua_State* L, cpchar filename);
    int open_luaxlsx(lua_State* L);
}
extern "C" LUALIB_API int luaopen_luaxlsx(lua_State* L);
```

- `open_excel()`：文件名为空抛 `"open excel: filename is empty"`；打开失败抛 `"open excel failed: < reason >"`。
- `open_luaxlsx()`：注册 `workbook`、`excel_file` 两个类并创建 `xlsx` 表，`register_lib("xlsx", ...)` 设为全局。
- 与 timer / json / stdfs 不同，**未在 `dynmic.cpp` 中 `luaL_requiref`**，需 `require("luaxlsx")` 动态加载。

#### 2.1.2 核心 C++ 类

```cpp
// excel.h
class workbook {
    string name;                 // sheet 名
    uint32_t last_row, last_col; // 有效行列范围
    int get_cell_value(lua_State* L, uint32_t row, uint32_t col);  // 1-based
    int set_cell_value(lua_State* L, uint32_t row, uint32_t col);  // 值在栈索引 3
    void save();                 // 重建 sheetData 与 dimension
};

class excel_file {
    void open(cpchar filename);                       // miniz 解包
    int save(lua_State* L, cpchar filename);          // 打包写出
    workbook* open_workbook(lua_State* L, cpchar name);      // 按 sheet 名
    vector<workbook*> all_workbooks(lua_State* L);           // 全部 sheet
};
```

| 类 / 方法 | 说明 |
| --- | --- |
| `workbook::get_cell_value` | 读取 `(row, col)`，单元格为空时压入 0 个返回值（Lua 得到 `nil`）；日期 / 带格式单元格见 §1.2 |
| `workbook::set_cell_value` | 写入或清空单元格，自动扩展行列范围 |
| `workbook::save` | 由 `excel_file::save()` 内部调用，重建工作表 XML |
| `excel_file::open` | 解包并解析 workbook / styles / sharedStrings / worksheet |
| `excel_file::save` | 写出 xlsx；文件名为空或无法创建 zip 时抛错 |
| `excel_file::open_workbook` | 按名称查 sheet，未找到返回 `nullptr`（Lua 侧 `nil`） |
| `excel_file::all_workbooks` | 返回全部 sheet 列表 |

### 2.2 Lua 层 API

#### 2.2.1 `xlsx` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `xlsx.open(filename)` | xlsx / xlsm 文件路径 | `excel_file` 对象 | 打开失败抛 error；模块函数用点号调用 |

#### 2.2.2 `excel_file` 对象

所有方法用**冒号**调用。

| 方法 / 属性 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `excel:workbooks()` | 无 | `workbook[]` | 全部工作表数组 |
| `excel:open(name)` | sheet 名 | `workbook` / `nil` | 按名打开工作表 |
| `excel:save(path)` | 输出路径 | 无 | 另存为 xlsx；可 `local f = excel.save; f(excel, path)` 调用 |

#### 2.2.3 `workbook` 对象

所有方法用**冒号**调用，行列均从 **1** 开始。

| 方法 / 属性 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `book.name` | — | `string` | sheet 名，如 `"Sheet1"` |
| `book.last_row` | — | `number` | 有效最大行号 |
| `book.last_col` | — | `number` | 有效最大列号 |
| `book:get_cell_value(row, col)` | 1-based 行列 | 值 / `值, fmt_id, fmt_code` / `nil` | 空单元格返回 `nil`；带格式可能返回 3 值 |
| `book:set_cell_value(row, col, value)` | 1-based 行列；值 | 无 | 值为 `nil` 时清空；类型决定写入形式 |

---

## 3. 用法

### 3.1 打开并读取单元格

`tools/excel2lua` 的配置表读取模式：

```lua
require("luaxlsx")

local excel = xlsx.open("config/skill.xlsx")
local book = excel:open("Skill")           -- 按 sheet 名
log_info("sheet: {}, rows: {}, cols: {}", book.name, book.last_row, book.last_col)

local a1 = book:get_cell_value(1, 1)       -- 第 1 行第 1 列
-- 带格式单元格取第一个值即可
local value, fmt_id, fmt_code = book:get_cell_value(2, 3)
```

### 3.2 遍历全部工作表

```lua
for _, book in ipairs(excel:workbooks()) do
    log_info("sheet: {}", book.name)
    if book.last_row > 0 and book.last_col > 0 then
        local head = book:get_cell_value(4, 1)   -- 例如第 4 行是表头
    end
end
```

### 3.3 按扩展名动态选择库

`excel2lua` 的 `load_workbook` 做法，一份入口同时支持 xlsx / xlsm / csv：

```lua
local function load_workbook(ext, filename)
    if ext == ".xlsx" or ext == ".xlsm" then
        require("luaxlsx")
        return xlsx.open(filename)
    end
    if ext == ".csv" then
        require("luacsv")
        return csv.open(filename)
    end
end
```

### 3.4 修改单元格并另存

```lua
require("luaxlsx")
local excel = xlsx.open("template.xlsx")
local book = excel:open("Sheet1")

book:set_cell_value(1, 1, "marker")
book:set_cell_value(2, 2, 123)
book:set_cell_value(3, 3, nil)      -- 清空单元格

excel:save("output.xlsx")                 -- 原文件不变，写到新路径
-- 或：local save = excel.save; save(excel, "copy.xlsx")
```

### 3.5 注意事项

1. **先 `require("luaxlsx")`**：否则 `xlsx` 全局表不存在。
2. **对象方法一律冒号**：`book:get_cell_value(1, 1)`；点号会因缺少 self 报错。
3. **行列从 1 开始**：与 Lua 数组习惯一致，0 越界返回 `nil`。
4. **空单元格返回 `nil`**：读取后先判空再用；`get_cell_value` 在无值时压入 0 个返回值。
5. **日期值已被换算为 Unix 秒**（含 -28800 时区修正），不是 Excel 原始序列号。
6. **带格式单元格返回 3 个值**：多接收时第一个才是值，否则只取第一项。
7. **保存是另存**：`save(path)` 写到指定路径，不覆盖打开的原文件（除非路径相同）。
8. **仅支持 xlsx / xlsm**：由 miniz 解 zip，老式 `.xls` 二进制格式不支持。
9. **测试需外部文件**：`xlsx_test.lua` 的用例依赖传入的 xlsx 文件地址（`addr`），无文件时收不到有效 workbook。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/luaxlsx/src/luaxlsx.cpp` | `xlsx` 库注册入口；`open_excel`、`workbook` / `excel_file` 类绑定 |
| `extend/luaxlsx/src/excel.h` | xlsx 解包、单元格模型、值 / 格式解析、写回；`cell` / `workbook` / `excel_file` |
| `extend/luaxlsx/src/miniz.h`、`pugixml.hpp` | zip 解压 / 压缩与 XML 解析第三方库 |
| `extend/luaxlsx/luaxlsx.lmak`、`luaxlsx.mak`、`luaxlsx.vcxproj` | xlsx 模块构建配置 |
| `extend/luakit/include/lua_kit.h` | `new_class` / `register_lib` 绑定机制 |
| `tools/excel2lua/excel2lua.lua` | `require("luaxlsx")`、`xlsx.open()`、`book:get_cell_value()` 的配置表导出主流程 |
| `server/test/config/xlsx_test.lua` | xlsx 打开、属性、单元格读写与另存测试用例 |

**调用链速查**

```text
require("luaxlsx") → xlsx.open(path)
  └─ open_excel() → excel_file::open()          -- extend/luaxlsx/src/excel.h
      ├─ miniz 解包 xlsx (zip)
      ├─ read_workbook() → workbook{name,last_row,last_col}
      └─ read_worksheet() → cells[row][col]

  excel:open("Sheet1") → workbook*
  book:get_cell_value(r,c) → cell::get_value()
      ├─ 日期格式 → Unix 秒
      └─ 共享字符串 / 内联字符串 → string
  book:set_cell_value(r,c,v) → cell::set_value()
  excel:save(path) → book.save() → miniz 写 zip
```
