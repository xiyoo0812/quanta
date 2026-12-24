# KV 存储（LMDB）

`lmdb` 是 Quanta 引擎的高性能嵌入式 KV 存储扩展库，承担进程内 / 本地的结构化数据缓存与自增 ID 分配：`driver/lmdb.lua` 在其上封装了 `put` / `get` / `puts` / `gets` / `del` / `iter` / `autoinc_id` 等高层接口，服务退出时自动关闭。库内部直接绑定 **LMDB（Lightning Memory-Mapped Database）** 的 C API，导出为全局表 `lmdb`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/lmdb/src/llmdb.cpp` | 注册 `lmdb` 库、枚举与 `mdb_driver` 类 |
| C++ 驱动层 | `extend/lmdb/src/llmdb.h` | `mdb_driver`：环境 / 事务 / DBI / 游标封装，键值编解码 |
| C++ 第三方库 | `extend/lmdb/src/mdb.c`、`midl.c`、`lmdb.h` | LMDB 本体（内存映射 B+ 树） |
| C++ 基础层 | `extend/luakit/include/lua_codec.h` | `codec_base`：值序列化 / 反序列化接口 |
| Lua 封装层 | `script/driver/lmdb.lua` | 单例 `quanta.lmdb`：自动事务、批量、迭代、自增 |
| Lua 测试 | `server/test/database/lmdb_test.lua` | 事务 / 游标 / quick / batch / 高层封装 / 持久化用例 |

---

## 1. 原理

### 1.1 整体链路

LMDB 是内存映射的 B+ 树存储：打开环境（`MDB_env`）后，所有读写都在事务（`MDB_txn`）中进行，通过数据库句柄（`MDB_dbi`）定位到某个"表"（sheet）。`mdb_driver` 把这些 C 概念映射成 Lua 方法，并用 `codec_base` 统一处理值的序列化。

```mermaid
flowchart LR
    subgraph 环境与环境配置
        A["lmdb.create()"] --> B["mdb_env_create()"]
        B --> C["set_mapsize / set_max_dbs / set_max_readers"]
        C --> D["driver:open(path, flags, mode)"]
    end

    subgraph 事务模型
        E["begin_txn(sheet)"] --> F["mdb_txn_begin()"]
        F --> G["mdb_dbi_open(MDB_CREATE) → _dbi"]
        G --> H["put / get / del / cursor_*"]
        H --> I["commit_txn() / abort_txn()"]
    end

    subgraph 值编解码
        J["Lua key/value"] --> K{"set_codec?"}
        K -->|有| L["codec.encode() → 二进制"]
        K -->|无| M["lua_tolstring（仅 string/number）"]
        L --> N["MDB_val → LMDB"]
        M --> N
        N --> O["读出 → codec.decode() 或 autonum"]
    end
```

关键设计点：

1. **一切读写皆事务**：底层 `put` / `get` / `del` 必须在已 `begin_txn` 的事务中执行；`quick_*` / `batch_*` 系列自动开事务并提交，`cursor_*` 用独立游标事务。
2. **一个 driver 一个环境**：`mdb_driver` 持有一个 `MDB_env`、一个写事务 `_txn`、一个只读事务 `_ro_txn`、一个游标 `_cur` 与当前 `_dbi`；表（sheet）通过 `begin_txn(name)` / `quick_*(key, val, name)` 的名称参数切换。
3. **codec 决定值的类型**：设置 codec 后，value 支持 nil / table / number / string / boolean（table 走 JSON 等序列化）；不设置时只接受 string / number，读出时对纯数字串做 `lua_push_autonum`。
4. **key 有长度上限**：`max_key_size = 4096`，codec 编码后的 key 用它做 `strncpy` 到固定缓冲 `m_keys`。

### 1.2 三组 API 层次

`mdb_driver` 提供三组操作粒度，理解它们的差异是正确使用 LMDB 的关键：

| 组别 | 方法 | 事务 | 适用场景 |
| --- | --- | --- | --- |
| **手动事务** | `begin_txn` → `put` / `get` / `del` → `commit_txn` / `abort_txn` | 显式管理 | 多步原子操作，如 `autoinc_id` 的读-改-写 |
| **quick 单条** | `quick_put` / `quick_get` / `quick_del` | 每次调用自动 begin + commit | 单条读写，业务最常用 |
| **batch 批量** | `batch_put` / `batch_get` / `batch_del` | 一次事务处理一批 | 批量导入 / 查询 |
| **cursor 游标** | `cursor_open` → `cursor_get` → `cursor_close` | 游标事务 | 范围遍历、前缀扫描 |

- `quick_put(key, value, sheet)`：`begin_txn` → `mdb_put` → `commit_txn`，返回 `rc`。
- `quick_get(key, sheet)`：用 `begin_rotxn()` 复用只读事务（`mdb_txn_reset` + `mdb_txn_renew`），返回 `value, rc`；未找到时 `value = nil, rc = MDB_NOTFOUND`。
- `batch_get(keys, sheet)`：入参是 key 数组，返回 `{key=value}` 字典与 rc；跳过 `MDB_NOTFOUND`。

### 1.3 返回值约定

lmdb 的方法返回 **LMDB 错误码整数**，常量在 `lmdb.MDB_CODE` 中。常用：

| 常量 | 含义 | 在 Lua 中 |
| --- | --- | --- |
| `MDB_SUCCESS` (0) | 成功 | 写操作判 `== MDB_SUCCESS` |
| `MDB_NOTFOUND` | 键不存在 | 读操作返回 `nil, MDB_NOTFOUND`，高层封装通常视作正常 |
| `MDB_MAP_FULL` | 映射空间已满 | 需增大 `set_mapsize` |
| `MDB_DBS_FULL` | DB 数量满 | 需增大 `set_max_dbs` |
| `MDB_KEYEXIST` | 键已存在 | 写入冲突 |

> `get` 系列固定返回 **2 个值** `(value, rc)`：成功是 `(值, MDB_SUCCESS)`，失败是 `(nil, 错误码)`。`del` 返回 boolean（`MDB_SUCCESS` 或 `MDB_NOTFOUND` 都为 `true`）。`cursor_get` 成功返回 `(rc, key, value)`，失败只返回 `(rc,)`。

### 1.4 codec 与高层封装

`script/driver/lmdb.lua` 使用 `luakit.luacodec()` 作为 codec（Lua 原生序列化），因此 table 可直接存取。高层封装进一步简化：

- `put` 成功返回 `nil`（而非 `true`），失败返回 `false`——这是 `driver/lmdb.lua:put` 的既有约定，测试中有明确断言。
- `get` / `gets` 把 `MDB_NOTFOUND` 与 `MDB_SUCCESS` 都视作正常，返回 `data, true`。
- `autoinc_id()` 用手动事务实现读-改-写：`begin_txn()` → `get` → `put(id+1)` → `commit_txn()`，依赖 LMDB 事务的原子性。
- `iter(sheet, key)` 返回迭代器闭包，首次 `MDB_FIRST`（或 `MDB_SET` 定位到 key），后续 `MDB_NEXT`，遍历结束自动 `cursor_close`。测试注释指出：`iter` 遇到 boolean key 会抛错（已知限制）。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/lmdb/src/llmdb.cpp
namespace llmdb {
    static int32_t open_lmdb(lua_State* L);  // 注册类与 5 组枚举
}
extern "C" LUALIB_API int luaopen_lmdb(lua_State* L);
```

- `create()` 内部 `mdb_env_create()`，失败抛 Lua error。
- `open_lmdb()` 注册 `mdb_driver` 类和 5 组枚举：`MDB_ENV_FLAG`、`MDB_CODE`、`MDB_DBI_FLAG`、`MDB_CUR_OP`、`MDB_WRITE_FLAG`。
- 与 timer / json 等静态注册库不同，`lmdb` 需 `require("lmdb")` 动态加载。

#### 2.1.2 枚举常量

| 枚举表 | 用途 | 常用值 |
| --- | --- | --- |
| `lmdb.MDB_CODE` | 返回码 | `MDB_SUCCESS`、`MDB_NOTFOUND`、`MDB_KEYEXIST`、`MDB_MAP_FULL`、`MDB_DBS_FULL`、`MDB_INVALID` 等 |
| `lmdb.MDB_ENV_FLAG` | 环境打开选项 | `MDB_NOSUBDIR`（单文件）、`MDB_RDONLY`、`MDB_NOSYNC`、`MDB_WRITEMAP` 等 |
| `lmdb.MDB_DBI_FLAG` | 数据库打开选项 | `MDB_CREATE`（不存在则创建）、`MDB_DUPSORT`、`MDB_INTEGERKEY` 等 |
| `lmdb.MDB_CUR_OP` | 游标操作 | `MDB_FIRST`、`MDB_NEXT`、`MDB_SET`、`MDB_SET_RANGE`、`MDB_LAST`、`MDB_PREV` 等 |
| `lmdb.MDB_WRITE_FLAG` | 写入选项 | `MDB_NOOVERWRITE`、`MDB_APPEND`、`MDB_CURRENT` 等 |

#### 2.1.3 `mdb_driver` 核心方法

```cpp
// extend/lmdb/src/llmdb.h
class mdb_driver {
    int32_t open(const char* path, uint32_t flags, int mode);   // mdb_env_open
    int32_t set_mapsize(size_t size);                           // mdb_env_set_mapsize
    int32_t set_max_dbs(size_t count);                         // mdb_env_set_maxdbs
    int32_t set_max_readers(uint32_t count);
    int32_t begin_txn(const char* name);                        // txn_begin + dbi_open(MDB_CREATE)
    int32_t commit_txn();
    void abort_txn();
    int put(lua_State* L);                                      // 返回 rc
    int get(lua_State* L);                                      // 返回 value, rc
    void set_codec(codec_base* codec);
};
```

| 方法 | 关键实现 | 说明 |
| --- | --- | --- |
| `open` | `mdb_env_open` | `flags` 传枚举值（如 `MDB_NOSUBDIR`），`mode` 为文件权限（如 `0644`） |
| `begin_txn` | `mdb_txn_begin` + `mdb_dbi_open(name, MDB_CREATE)` | 创建写事务并打开 / 创建名为 `name` 的 DB |
| `begin_rotxn` | 复用 `_ro_txn` 并 `reset` / `renew` | 只读事务复用，避免频繁创建 |
| `set_codec` | 保存 `codec_base*` | 决定 value 的序列化方式 |
| `read_key` / `read_value` | `codec->encode()` 或 `lua_tolstring` | key 只接受 string / number，value 有 codec 时支持更多类型 |
| `push_value` | `codec->decode()` 或 `lua_push_autonum` | 解码失败时回退为原始二进制 string |

### 2.2 Lua 层 API

#### 2.2.1 `lmdb` 库

| 函数 | 返回 | 说明 |
| --- | --- | --- |
| `lmdb.create()` | `mdb_driver` 对象 | 创建环境实例；失败抛 error |

#### 2.2.2 环境与事务方法

| 方法 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `db:open(path, flags, mode)` | 路径；`MDB_ENV_FLAG`；权限 | `rc` | 打开环境；`MDB_NOSUBDIR` 表示单文件 |
| `db:close()` | 无 | 无 | 关闭环境（析构时也会调用） |
| `db:sync(force)` | 是否强制 | `rc` | `mdb_env_sync`，刷盘持久化 |
| `db:set_flags(flags, onoff)` | 标志；开关 | `rc` | 环境标志设置 |
| `db:set_mapsize(size)` | 字节数 | `rc` | 映射空间大小，需在 open 前设置 |
| `db:set_max_dbs(count)` | 数量 | `rc` | 最大 DB 数，需在 open 前设置 |
| `db:set_max_readers(count)` | 数量 | `rc` | 最大并发读事务数 |
| `db:set_codec(codec)` | codec 对象 | 无 | 设置值编解码器，如 `luakit.luacodec()` |
| `db:begin_txn(name)` | sheet 名 | `rc` | 开始写事务并打开 DB；name 省略时用空 DB |
| `db:commit_txn()` | 无 | `rc` | 提交事务 |
| `db:abort_txn()` | 无 | 无 | 中止事务 |
| `db:reset_txn()` | 无 | 无 | 重置写事务 |

#### 2.2.3 读写方法

| 方法 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `db:put(key, value)` | key；value | `rc` | 在**当前事务**写入 |
| `db:get(key)` | key | `value, rc` | 在当前事务读取；未找到返回 `nil, MDB_NOTFOUND` |
| `db:del(key, value)` | key；可选 value | `boolean` | 删除键（带 value 时仅删匹配的重复值） |
| `db:quick_put(key, value, sheet)` | key；value；sheet 名（可省略） | `rc` | 自动事务单条写 |
| `db:quick_get(key, sheet)` | key；sheet 名 | `value, rc` | 自动只读事务单条读 |
| `db:quick_del(key, sheet, value)` | key；sheet；可选 value | `rc` | 自动事务单条删 |
| `db:batch_put(table, sheet)` | `{key=value}`；sheet | `rc` | 一个事务批量写 |
| `db:batch_get(keys, sheet)` | key 数组；sheet | `result, rc` | 批量读，返回 `{key=value}`；跳过不存在的键 |
| `db:batch_del(keys, sheet)` | key 数组；sheet | `rc` | 一个事务批量删 |
| `db:drop(sheet, del)` | sheet；是否删 DB | `rc` | 在**当前事务**删除 / 清空 DB |
| `db:quick_drop(sheet, del)` | sheet；是否删 DB | `rc` | 自动事务版本 |

> sheet 名在 `quick_*` / `batch_*` 中是最后一个参数；省略时使用默认（空名）数据库。高层封装 `driver/lmdb.lua` 会统一补上默认 sheet。

#### 2.2.4 游标方法

| 方法 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `db:cursor_open(sheet)` | sheet 名 | `rc` | 打开游标事务 |
| `db:cursor_get(key, op)` | 起始 key；`MDB_CUR_OP` | `rc, key, value` | 按操作定位；失败只返回 `rc` |
| `db:cursor_put(key, value, flag)` | key；value；`MDB_WRITE_FLAG` | `rc` | 游标写入 |
| `db:cursor_del(flag)` | 删除标志 | `rc` | 删除当前项 |
| `db:cursor_close()` | 无 | 无 | 关闭游标并提交事务 |

---

## 3. 用法

### 3.1 初始化与基本读写（手动事务）

```lua
local lmdb = require("lmdb")
local MDB_SUCCESS = lmdb.MDB_CODE.MDB_SUCCESS
local MDB_NOTFOUND = lmdb.MDB_CODE.MDB_NOTFOUND
local MDB_NOSUBDIR = lmdb.MDB_ENV_FLAG.MDB_NOSUBDIR

local db = lmdb.create()
db:set_max_dbs(10)
db:set_codec(luakit.luacodec())          -- value 支持 table 等类型
db:open("./data/test.mdb", MDB_NOSUBDIR, 0644)

-- 写：begin → put → commit
db:begin_txn("test")
db:put("k1", 100)
db:put("k2", "hello")
db:commit_txn()

-- 读
db:begin_txn("test")
local v, rc = db:get("k1")
if rc == MDB_SUCCESS then
    log_info("k1 = {}", v)
elseif rc == MDB_NOTFOUND then
    log_info("k1 not found")
end
db:commit_txn()
```

### 3.2 quick 系列（免手动事务）

```lua
db:quick_put("q1", { a = 1 }, "test")    -- table 值，返回 rc
local v, rc = db:quick_get("q1", "test")
log_info("a = {}", v.a)
db:quick_del("q1", "test")
```

### 3.3 batch 批量操作

```lua
db:batch_put({ b1 = "v1", b2 = "v2", b3 = "v3" }, "test")
local result, rc = db:batch_get({ "b1", "b2" }, "test")   -- result = {b1="v1", b2="v2"}
db:batch_del({ "b1", "b2" }, "test")
```

### 3.4 游标遍历

```lua
local MDB_FIRST = lmdb.MDB_CUR_OP.MDB_FIRST
local MDB_NEXT  = lmdb.MDB_CUR_OP.MDB_NEXT

db:cursor_open("test")
local _, _, value = db:cursor_get("", MDB_FIRST)
while value do
    log_info("value = {}", value)
    _, _, value = db:cursor_get(0, MDB_NEXT)
end
db:cursor_close()                        -- 关闭时自动提交事务
```

### 3.5 高层封装 `quanta.lmdb`

```lua
import("driver/lmdb.lua")
local hdb = quanta.lmdb
hdb:open("game", "test")                 -- 文件名 game.mdb，默认 sheet "test"

hdb:put("name", "alice")                 -- 成功返回 nil，失败返回 false
local value, ok = hdb:get("name")        -- ok = true（含未找到）
hdb:puts({ k1 = 1, k2 = 2 })             -- 批量写
local values, ok = hdb:gets({ "k1", "k2" })
hdb:del("name")
local id_ok, code, id = hdb:autoinc_id() -- 原子自增
for key, value in hdb:iter() do          -- 游标迭代器
    log_info("{}={}", key, value)
end
```

### 3.6 持久化与关闭

```lua
db:quick_put("persist_key", { v = 42 }, "persist")
db:sync(true)                            -- 刷盘
db:close()                               -- 关闭环境；重新 open 后数据仍在
```

服务退出时 `driver/lmdb.lua` 通过 `update_mgr:attach_quit` 自动调用 `close()`。

### 3.7 注意事项

1. **先 `require("lmdb")`**：C 库名即 `lmdb`，注册后全局表也是 `lmdb`（`register_lib("lmdb", ...)`）。
2. **读 / 写必须配对事务**：`put` / `get` / `del` 依赖当前 `_txn`，忘记 `begin_txn` 会操作默认 DB 或出错；单条操作优先用 `quick_*`。
3. **map size 与 max_dbs 要在 open 前设置**：`set_mapsize` / `set_max_dbs` 影响环境初始化，打开后再改不生效。
4. **`get` 返回两个值**：第一个是值，第二个是 rc；`MDB_NOTFOUND` 通常不是错误，高层封装视作正常。
5. **codec 决定 value 类型**：没设 codec 时只能存 string / number；设了 `luacodec()` 才能直接存 table。key 始终只接受 string / number，且编码后不超过 4096 字节。
6. **`MDB_NOSUBDIR` 用单文件**：不带此标志时 path 是目录；测试与封装都用单文件。
7. **批量接口的参数形态**：`batch_put` 是 `{key=value}` 字典，`batch_get` / `batch_del` 是 key 数组。
8. **游标遍历要 `cursor_close`**：否则事务不提交；`iter` 遇到 boolean key 会抛错（已知限制）。
9. **测试参考**：`server/test/database/lmdb_test.lua` 覆盖事务、游标、quick / batch、高层封装与文件持久化。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/lmdb/src/llmdb.cpp` | `lmdb` 库注册入口；`mdb_driver` 类绑定与 5 组枚举 |
| `extend/lmdb/src/llmdb.h` | `mdb_driver` 实现：环境 / 事务 / DBI / 游标、键值编解码、`max_key_size` |
| `extend/lmdb/src/lmdb.h`、`mdb.c`、`midl.c` | LMDB 第三方库本体 |
| `extend/lmdb/lmdb.lmak`、`lmdb.mak`、`lmdb.vcxproj` | lmdb 模块构建配置 |
| `extend/luakit/include/lua_codec.h` | `codec_base` 抽象，供 `set_codec` 挂载序列化器 |
| `script/driver/lmdb.lua` | 高层单例 `quanta.lmdb`：`put` / `get` / `puts` / `gets` / `del` / `iter` / `autoinc_id` |
| `script/basic/basic.lua` | `luakit.luacodec()` 等基础工具（用于 `set_codec`） |
| `server/test/database/lmdb_test.lua` | LMDB 功能测试用例 |
| `script/driver/sqlite.lua` | 同为 KVDB 驱动的对照实现（sqlite 版本） |

**调用链速查**

```text
require("lmdb")
  └─ lmdb.create() → mdb_env_create()
      └─ set_max_dbs / set_mapsize / set_codec
      └─ open(path, MDB_NOSUBDIR, 0644)

手动事务:
  begin_txn(sheet) → mdb_txn_begin + mdb_dbi_open(MDB_CREATE)
    └─ put/get/del → codec.encode/decode → mdb_put/mdb_get/mdb_del
  commit_txn() → mdb_txn_commit

快捷接口:
  quick_put/quick_get/quick_del  → 自动 begin + commit（读用只读事务复用）
  batch_put/batch_get/batch_del  → 单事务批量

游标:
  cursor_open → cursor_get(FIRST/NEXT/SET) → cursor_close

高层: quanta.lmdb (script/driver/lmdb.lua)
  put/get/puts/gets/del/iter/autoinc_id → quick_* / batch_* / cursor_*
```
