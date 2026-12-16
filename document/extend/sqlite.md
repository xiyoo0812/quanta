# SQLite 数据库（SQLite）

`sqlite` 是 Quanta 引擎的嵌入式关系数据库扩展库，与 `lmdb` 一起构成 KVDB 层：`driver/sqlite.lua` 在其上封装了建表、预编译语句缓存、`put` / `get` / `del` / `autoinc_id` 等高层接口，数据以 BLOB 形式存储并自动序列化。库内部直接绑定 **SQLite3** 的 C API，导出为全局表 `sqlite`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/lsqlite/src/lsqlite.cpp` | 注册 `sqlite` 库、返回码枚举与两个类 |
| C++ 驱动层 | `extend/lsqlite/src/lsqlite.h` | `sqlite_driver`（连接 / 执行）与 `sqlite_stmt`（预编译语句） |
| C++ 第三方库 | `extend/lsqlite/src/sqlite3.c`、`sqlite3.h` | SQLite3 本体 |
| C++ 基础层 | `extend/luakit/include/lua_codec.h` | `codec_base`：BLOB 与 Lua 值的序列化 |
| Lua 封装层 | `script/driver/sqlite.lua` | 单例 `quanta.sqlite`：建表、prepare 缓存、KV 存取、自增 |
| Lua 测试 | `server/test/database/sqlite_test.lua` | DDL / DML / find / prepare / bind / 事务用例 |

---

## 1. 原理

### 1.1 整体链路

SQLite 的使用分两条路径：**直接执行 SQL**（`exec` / `find`）与**预编译语句**（`prepare` → `bind` → `exec` / `run`）。后者把 SQL 编译一次、绑定参数反复执行，是 `driver/sqlite.lua` 的主要方式。值以 BLOB 存储时通过 codec 序列化，因此 Lua table 可直接入库。

```mermaid
flowchart LR
    subgraph 连接
        A["sqlite.create()"] --> B["sqlite_driver"]
        B --> C["set_codec(jsoncodec())"]
        B --> D["open(path, 默认 :memory:)"]
    end

    subgraph 直接执行
        E["exec(sql)"] --> F["sqlite3_exec() → rc"]
        G["find(sql)"] --> H["sqlite3_get_table()"]
        H --> I["{列名=值} 数组 + rc"]
    end

    subgraph 预编译语句
        J["prepare(sql)"] --> K["sqlite_stmt"]
        K --> L["bind(位置/命名, 值)"]
        L --> M["exec() / run(...)"]
        M --> N["sqlite3_step() 循环取行"]
        N --> O["{列名=值} 数组 + rc"]
    end

    subgraph BLOB 编解码
        P["Lua table"] --> Q["codec.encode() → BLOB"]
        Q --> R["sqlite3_bind_blob"]
        S["sqlite3_column_blob"] --> T["codec.decode() → Lua 值"]
    end
```

关键设计点：

1. **返回码优先**：所有执行方法都先返回 SQLite 错误码（`SQLITE_CODE`），失败时追加错误信息字符串；调用方以 `rc == SQLITE_OK / SQLITE_DONE` 判定成功。
2. **两类查询**：`find(sql)` 一步到位（内部 `sqlite3_get_table`，返回 `{列名=值}` 数组）；`prepare` + `run` 适合重复执行，可绑定参数。
3. **codec 决定 BLOB 语义**：`set_codec(jsoncodec())` 后，table 值编码成 BLOB 入库、读取时反序列化回 table；BLOB 解码失败时回退为原始字符串。
4. **默认内存库**：`open()` 不传路径时使用 `":memory:"`，测试与业务都传具体文件。

### 1.2 返回码与错误

返回码常量在 `sqlite.SQLITE_CODE` 中，常用：

| 常量 | 含义 | 场景 |
| --- | --- | --- |
| `SQLITE_OK` | 成功 | `open` / `exec` / `find` / `prepare` |
| `SQLITE_ROW` | 还有数据行 | `stmt.exec` 遍历中 |
| `SQLITE_DONE` | 执行完成 | `stmt.exec` / `stmt.run` 成功结束 |
| `SQLITE_ERROR` | 一般错误 | 失败时附带 `sqlite3_errmsg` |
| `SQLITE_BUSY` / `SQLITE_LOCKED` | 忙 / 锁 | 并发冲突 |
| `SQLITE_CONSTRAINT` | 约束冲突 | 主键 / 唯一键冲突 |
| `SQLITE_NOTFOUND` | 未找到 | 高层封装用作"无数据"判断 |

`handler_err()` 统一约定：`rc == SQLITE_OK` 时只压入 rc（1 个返回值），否则压入 `rc, errmsg`（`SQLITE_ERROR` 时）。因此失败时常用 `local rc, err = driver.exec(...)` 接收。

> 注意 `sqlite_stmt::exec` 成功结束返回 `SQLITE_DONE`，而 `sqlite_driver::exec` 成功返回 `SQLITE_OK`——两者不同，测试中对 stmt 的判断写 `rc == SQLITE_OK or rc == SQLITE_DONE`。

### 1.3 查询结果结构

`find(sql)` 与 `stmt.exec()` / `stmt.run()` 都返回**数组 + rc**：`rc, rows`，其中 `rows[i]` 是 `{列名 = 值}` 的字典。

- `find` 用 `sqlite3_get_table`，第一行是列名，按 `列名 → 值` 填入；值经 `lua_push_autonum` 处理（纯整数串转 number）。
- `stmt.exec` 用 `sqlite3_step` 逐行 `sqlite3_column_*`，按列类型映射：INTEGER → integer、FLOAT → number、TEXT → string、BLOB → codec 解码、NULL → nil。
- `driver/sqlite.lua:get()` 取 `data[1].VALUE`（BLOB 列解码后的 table）。

### 1.4 预编译语句的参数绑定

`sqlite_stmt` 支持两种绑定方式：

| 方法 | 形式 | 说明 |
| --- | --- | --- |
| `bind(index, value)` | 位置下标或 `:name` 命名 | 用 `sqlite3_bind_parameter_index` 解析命名参数；下标从 1 开始 |
| `bind({ [1]=v, [":name"]=v })` | 表 | key 为位置或命名，遍历绑定 |
| `run(v1, v2, ...)` | 可变参数 | 按 `1..top` 顺序绑定后立即 `exec`（最常用） |
| `run({ ... })` | 表 | 绑定表中的键值对后立即 `exec` |

`bind_value()` 的类型映射：nil → NULL、boolean → int、integer → int、float → double、string → text（`SQLITE_TRANSIENT`）、table → BLOB（需 codec，否则抛 `"not suppert"`）。

### 1.5 高层封装的 KV 模式

`script/driver/sqlite.lua` 把所有业务数据装进一张表：`KEY <TEXT|INTEGER> PRIMARY KEY, VALUE BLOB`，用三条预编译语句完成 KV 操作：

```text
init_sheet(sheet, primary_id)
  └─ CREATE TABLE IF NOT EXISTS sheet (KEY type PRIMARY KEY, VALUE BLOB)
  └─ register_prepare(sheet)
      ├─ SELECT VALUE FROM sheet WHERE KEY = ?   → select
      ├─ REPLACE INTO sheet (KEY, VALUE) VALUES (?, ?) → update
      └─ DELETE FROM sheet where KEY=?           → delete

put(id, data, sheet) → update.run(id, data)      -- data 经 codec 编成 BLOB
get(id, sheet)       → select.run(id) → data[1].VALUE
del(id, sheet)       → delete.run(id)
autoinc_id()         → find("INSERT ...; SELECT last_insert_rowid()")
```

`prepares` 表按 sheet 缓存三类语句，`close()` 时统一 `stmt.close()` 再关连接。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/lsqlite/src/lsqlite.cpp
namespace lsqlite {
    static int open_lsqlite(lua_State* L);
}
extern "C" LUALIB_API int luaopen_lsqlite(lua_State* L);
```

- `create()` 返回新的 `sqlite_driver` 实例。
- 注册 `sqlite_stmt`、`sqlite_driver` 两个类与 `SQLITE_CODE` 枚举表，`register_lib("sqlite", ...)` 设为全局。
- 与 lmdb 类似，`sqlite` 需 `require("lsqlite")` 动态加载。

#### 2.1.2 核心 C++ 类

```cpp
// extend/lsqlite/src/lsqlite.h
class sqlite_driver {
    int open(lua_State* L);          // sqlite3_open，默认 ":memory:"
    int exec(lua_State* L);          // sqlite3_exec
    int find(lua_State* L);          // sqlite3_get_table → {列名=值}[]
    int prepare(lua_State* L);       // sqlite3_prepare_v2 → sqlite_stmt
    int changes(lua_State* L);
    int last_insert_rowid();
    void interrupt();
    void set_codec(codec_base* codec);
};

class sqlite_stmt {
    int bind(lua_State* L);
    int run(lua_State* L);           // 绑定 + exec
    int exec(lua_State* L);          // sqlite3_step 循环取行
    void reset();
    void close();
    const char* sql();
    int parameter_count();
};
```

| 方法 | 关键实现 | 说明 |
| --- | --- | --- |
| `driver::open` | `sqlite3_open(path ?: ":memory:")` | 打开后先 `close()` 旧连接 |
| `driver::find` | `sqlite3_get_table` + `lua_push_autonum` | 列名作 key，返回 `rc, rows` |
| `driver::prepare` | `sqlite3_prepare_v2` | 成功压入 `rc, stmt` 对象 |
| `stmt::exec` | `sqlite3_step` 循环 | 成功返回 `SQLITE_DONE` / `SQLITE_ROW` |
| `stmt::run` | `bind_value` + `exec` | 位置参数按 `1..top` 绑定 |
| `push_column` | 按 `sqlite3_column_type` | TEXT 保留长度，BLOB 经 codec 解码 |

### 2.2 Lua 层 API

#### 2.2.1 `sqlite` 库

| 函数 | 返回 | 说明 |
| --- | --- | --- |
| `sqlite.create()` | `sqlite_driver` 对象 | 创建连接实例 |

#### 2.2.2 `sqlite_driver` 对象

| 方法 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `driver.open(path)` | 路径（默认 `":memory:"`） | `rc [, errmsg]` | 打开 / 重开数据库 |
| `driver.close()` | 无 | 无 | 关闭连接（析构时也会调用） |
| `driver.exec(sql)` | SQL 字符串 | `rc [, errmsg]` | 执行无返回集的 SQL（DDL / DML / 事务） |
| `driver.find(sql)` | SQL 字符串 | `rc, rows` | 查询，返回 `{列名=值}` 数组 |
| `driver.prepare(sql)` | SQL 字符串 | `rc, stmt` | 预编译语句 |
| `driver.changes()` | 无 | `rc [, errmsg]` | 最近一次变更行数（注意返回的是 rc 形式的封装） |
| `driver.last_insert_rowid()` | 无 | `number` | 最后插入的 rowid |
| `driver.interrupt()` | 无 | 无 | 中断正在执行的操作 |
| `driver.set_codec(codec)` | codec 对象 | 无 | 设置 BLOB 序列化器，如 `json.jsoncodec()` |

#### 2.2.3 `sqlite_stmt` 对象

| 方法 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `stmt.bind(index, value)` | 位置下标或 `:name`；值 | 无 | 绑定单个参数 |
| `stmt.bind(table)` | `{key=value}` | 无 | 批量绑定 |
| `stmt.run(...)` | 可变参数 / 表 | `rc, rows` | 绑定后立即执行 |
| `stmt.exec()` | 无 | `rc, rows` | 执行已绑定的语句 |
| `stmt.reset()` | 无 | 无 | 重置语句以便重复执行 |
| `stmt.close()` | 无 | 无 | 释放语句 |
| `stmt.sql()` | 无 | `string` | 返回 SQL 文本 |
| `stmt.parameter_count()` | 无 | `number` | 参数个数 |

---

## 3. 用法

### 3.1 连接与直接执行

```lua
local sqlite = require("lsqlite")
local json = require("ljson")
local SQLITE_OK = sqlite.SQLITE_CODE.SQLITE_OK

local driver = sqlite.create()
driver.set_codec(json.jsoncodec())       -- table ↔ BLOB
local rc = driver.open("./data/test.db") -- 不传参数用 :memory:
assert(rc == SQLITE_OK)

local rc, err = driver.exec("create table PLAYER (KEY int primary key, VALUE text, SCORE int)")
driver.exec("insert into PLAYER (KEY, VALUE, SCORE) values (1, 'Paul', 80)")

local code, rows = driver.find("select VALUE, SCORE from PLAYER where KEY = 1")
log_info("{} / {}", rows[1].VALUE, rows[1].SCORE)
```

### 3.2 prepare + bind + exec

```lua
local code, stmt = driver.prepare("insert into PLAYER (KEY, VALUE, SCORE) values (?, ?, ?)")
stmt.bind(1, 2)
stmt.bind(2, "Paul2")
stmt.bind(3, 90)
local rc = stmt.exec()                    -- SQLITE_DONE 表示成功
stmt.close()
```

### 3.3 run 快捷执行

```lua
local code, stmt = driver.prepare("select VALUE from PLAYER where KEY = ?")
local rc, rows = stmt.run(3)              -- 绑定 + 执行一步完成
log_info("{}", rows[1].VALUE)
stmt.close()
```

### 3.4 事务

```lua
driver.exec("begin")
driver.exec("insert into PLAYER (KEY, VALUE, SCORE) values (99, 'tmp', 1)")
local rc, err = driver.exec("rollback")   -- 回滚后数据不变
```

### 3.5 高层封装 `quanta.sqlite`

```lua
import("driver/sqlite.lua")
local db = quanta.sqlite
db:open("game")                           -- ./data/kvdb/game.db

db:put("player_1", { name = "alice", lv = 10 })   -- table 存为 BLOB
local data, ok = db:get("player_1")               -- 取回 table
db:del("player_1")
local id_ok, code, id = db:autoinc_id()           -- 自增 ID
```

`driver/sqlite.lua` 内部按 sheet 缓存三条预编译语句（select / update / delete），首次访问某张表时自动建表并注册。

### 3.6 注意事项

1. **先 `require("lsqlite")`**：C 库名是 `lsqlite`，注册后全局表名是 `sqlite`（`register_lib("sqlite", ...)`）。
2. **返回码是第一个返回值**：`exec` / `find` / `prepare` 成功是 `SQLITE_OK`，失败时第二个返回值是错误信息；stmt 成功结束是 `SQLITE_DONE`。
3. **BLOB 依赖 codec**：要直接存 table 必须 `set_codec(json.jsoncodec())`；未设 codec 时绑定 table 会抛 `"not suppert"`。
4. **stmt 用完要 close**：`driver/sqlite.lua` 在 `close()` 中统一关闭所有缓存的 stmt，避免连接无法释放。
5. **参数下标从 1 开始**：`bind(1, ...)` 对应第一个 `?`；命名参数传 `":name"` 字符串。
6. **`find` 值会 autonum**：纯整数字符串转 number，聚合结果（如 `sum`）可能是 number 也可能是字符串，测试中用 `tonumber()` 比较更稳妥。
7. **`changes` 返回的是 rc 封装**：源码用 `handler_err` 包装 `sqlite3_changes`，并非直接返回行数，使用前注意其实际语义。
8. **默认内存库**：`open()` 不传路径用 `":memory:"`，进程退出即丢失。
9. **测试参考**：`server/test/database/sqlite_test.lua` 覆盖 DDL / DML、`find` 聚合、`prepare` / `bind` / `run`、事务回滚。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/lsqlite/src/lsqlite.cpp` | `sqlite` 库注册入口；类绑定与 `SQLITE_CODE` 枚举 |
| `extend/lsqlite/src/lsqlite.h` | `sqlite_driver` / `sqlite_stmt` 实现：连接、执行、预编译语句、参数绑定、BLOB 编解码 |
| `extend/lsqlite/src/sqlite3.c`、`sqlite3.h` | SQLite3 第三方库本体 |
| `extend/lsqlite/lsqlite.lmak`、`lsqlite.mak`、`lsqlite.vcxproj` | sqlite 模块构建配置 |
| `extend/luakit/include/lua_codec.h` | `codec_base` 抽象，供 `set_codec` 挂载序列化器 |
| `extend/ljson/src/ljson.cpp` | `jsoncodec()` 来源（`script/driver/sqlite.lua` 用它序列化 BLOB） |
| `script/driver/sqlite.lua` | 高层单例 `quanta.sqlite`：建表、prepare 缓存、KV 存取、`autoinc_id` |
| `script/driver/lmdb.lua` | 同为 KVDB 驱动的对照实现（lmdb 版本） |
| `server/test/database/sqlite_test.lua` | SQLite 功能测试用例 |

**调用链速查**

```text
require("lsqlite")
  └─ sqlite.create() → sqlite_driver
      └─ set_codec(jsoncodec())
      └─ open(path)

直接执行:
  driver.exec(sql) → sqlite3_exec() → rc
  driver.find(sql) → sqlite3_get_table() → rc, {列名=值}[]

预编译:
  driver.prepare(sql) → sqlite_stmt
    └─ bind(index, value) / run(...) / exec() → sqlite3_step()
    └─ push_column(): INTEGER/FLOAT/TEXT/BLOB → Lua 值

高层: quanta.sqlite (script/driver/sqlite.lua)
  put/get/del → prepare 缓存(select/update/delete).run()
  autoinc_id() → find("... last_insert_rowid()")
```
