# 文件系统（STDFS）

`stdfs` 是 Quanta 引擎的跨平台文件系统扩展库：日志目录准备与滚动清理、配置 / 脚本热更新探测、数据库路径创建、机器人用例扫描等都依赖它。库本身是对 **C++17 `std::filesystem`** 的薄封装，把路径操作、目录遍历与文件查询导出为 Lua 全局表 `stdfs`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/lstdfs/src/lstdfs.cpp` | 封装 `std::filesystem`，导出 `stdfs` 全局表与 `copy_options` 枚举 |
| C++ 标准库 | C++17 `<filesystem>` | 路径分解、目录迭代、文件状态与磁盘操作 |
| C++ 基础层 | `extend/luakit/include/lua_function.h`、`lua_kit.h` | `variadic_return` 多返回值约定、`new_class` / `new_enum` 绑定 |
| Lua 使用层 | `script/basic/logger.lua`、`sandbox.lua` 等 | 日志清理、热更新探测、目录准备、用例扫描 |

---

## 1. 原理

### 1.1 整体链路

`stdfs` 不做任何缓存，也不维护自己的文件状态——每次调用都直接落到 `std::filesystem` 的系统调用。因此文档中的路径、时间戳、目录项都反映调用瞬间的真实磁盘状态。

```mermaid
flowchart LR
    subgraph 查询与解析 直接返回值
        A["Lua: stdfs.filename(path)"] --> B["lstdfs_xxx(fspath)"]
        B --> C["std::filesystem::<br/>path / status / file_size"]
        C --> D["转换为 string / bool / number 返回"]
    end

    subgraph 写操作 返回 ok, err
        E["Lua: stdfs.mkdir(path)"] --> F["lstdfs_xxx(L, ...)"]
        F --> G{"try / catch"}
        G -->|成功| H["variadic_return(L, true)"]
        G -->|异常| I["variadic_return(L, false, e.what())"]
    end

    subgraph 遍历 返回对象数组
        J["Lua: stdfs.dir(path)"] --> K["directory_iterator /<br/>recursive_directory_iterator"]
        K --> L["file_info{name, type}"]
        L --> M["new_class 绑定 → Lua userdata 数组"]
    end
```

关键设计点：

1. **薄封装、无状态**：所有函数都是对 `<filesystem>` 的一对一映射，没有虚拟文件系统或路径缓存。
2. **两类返回约定**：查询 / 解析类函数**直接返回值**（出错可能抛 Lua error）；写操作与遍历类函数用 `try / catch` 包裹，返回 `(ok, err)` 或 `(nil, err)`，**不会因异常中断业务**。
3. **路径即字符串**：C++ 侧参数是 `std::filesystem::path`，由 luakit 自动从 Lua string 转换；返回的 `path` 经 `native_to_lua` 转回 Lua string。
4. **跨平台分隔符**：`make_preferred()` 把路径转成当前系统的偏好形式（Windows 下 `/` → `\`）；`append()` 自动插入分隔符，`concat()` 则纯字符串拼接。

### 1.2 返回值约定

`variadic_return(L, ...)`（`lua_function.h`）把任意数量的 C++ 值依次压栈并返回个数。`lstdfs.cpp` 用它实现"成功 / 失败"二元返回：

| 形态 | 典型函数 | 成功 | 失败 |
| --- | --- | --- | --- |
| 布尔型 | `mkdir` / `chdir` / `remove` / `remove_file` / `copy` / `copy_file` / `rename` | `true` | `false, errmsg` |
| 值或错误 | `last_write_time` | 时间戳（秒） | `0, errmsg` |
| 数组或错误 | `dir` / `cleanbytime` | `file_info[]` / 删除数量 | `nil, errmsg` |
| 直接值 | `filename` / `extension` / `exists` / `file_size` 等 | 对应值 | 未捕获异常时抛 Lua error |

> 因此调用写操作应始终检查第一个返回值：`local ok, err = stdfs.mkdir(path); if not ok then log_err(...) end`。仅用 `if stdfs.mkdir(path) then` 判断也成立，但会丢失错误信息。

### 1.3 文件类型与 `file_info`

`filetype(path)` 与 `dir()` 返回的 `type` 字段都来自同一个 `get_file_type()`（内部调用 `std::filesystem::status()`），返回如下字符串之一：

| 字符串 | 含义 | 字符串 | 含义 |
| --- | --- | --- | --- |
| `none` | 状态未确定 | `regular` | 普通文件 |
| `not_found` | 路径不存在 | `directory` | 目录 |
| `symlink` | 符号链接 | `block` | 块设备 |
| `character` | 字符设备 | `fifo` | 管道 |
| `socket` | 套接字 | `unknown` | 未知类型 |
| `implementation-defined` | 实现自定义类型 | — | — |

`dir()` 返回的元素是 `file_info` 对象，通过 `new_class<file_info>` 绑定了两个属性：

| 属性 | 类型 | 内容 |
| --- | --- | --- |
| `name` | string | **完整路径**（即 `entry.path()`），不是文件名；需要目录名时再套 `filename()` |
| `type` | string | 上表中的文件类型字符串 |

`dir(path, recursive)` 的第二个参数决定是否递归：默认只遍历直接子项，`true` 时改用 `recursive_directory_iterator` 深入所有层级。

### 1.4 `cleanbytime`：按时间清理滚动文件

`cleanbytime(path, ext, seconds)` 是为日志滚动清理定制的函数，逻辑比普通"按扩展名删除"更严格：

```text
递归遍历 path 下所有条目
  1. 是目录？                → 跳过
  2. extension() != ext？    → 跳过（只处理指定后缀，如 ".log"）
  3. stem() 没有扩展名？     → 跳过  ← 关键：只匹配双后缀文件
  4. 最后写入距今 <= seconds？→ 跳过
  5. 否则 remove()，计数 +1
```

第 3 步意味着它**只清理形如 `app.log.20261212` 的多后缀文件**（`stem()` 为 `app.log`，本身还带 `.log` 扩展名），而不会误删 `app.log` 这种当前正在写入的日志文件。这正是日志库按天 / 按大小滚动后的命名形态。

`logger.clean()` 中的实际调用为 `cleanbytime(log_path, ".log", clean_time)`，`clean_time` 默认 `648000` 秒（7.5 天）。

```mermaid
flowchart TD
    A["cleanbytime(path, '.log', seconds)"] --> B["recursive_directory_iterator"]
    B --> C{"is_directory?"}
    C -->|是| B
    C -->|否| D{"extension == '.log'?"}
    D -->|否| B
    D -->|是| E{"stem().has_extension()?"}
    E -->|否| B
    E -->|是| F{"now - last_write_time > seconds?"}
    F -->|否| B
    F -->|是| G["remove() + count++"]
    G --> B
```

### 1.5 时间戳的来源

`last_write_time(path)` 不做简单返回：`std::filesystem` 的 `file_time_type` 与 `system_clock` 时钟不同，代码先做时钟基准换算再转成 `time_t`：

```cpp
auto ftime = last_write_time(path);
auto sctp = time_point_cast<system_clock::duration>(
    ftime - file_time_type::clock::now() + system_clock::now());
time_t cftime = system_clock::to_time_t(sctp);
```

对外表现为**秒级 Unix 时间戳**（`number`）。`sandbox.lua` 用它比较脚本文件的 `node.time` 与当前 `file_time`，一旦不同就触发热更新重载；函数失败返回 `0, errmsg`，热更新逻辑据此报错并中止本轮 reload。

### 1.6 路径分解与拼接语义

`std::filesystem::path` 的分解是纯词法操作，不访问磁盘：

```text
/a/b/file.txt
├─ root_name()        → "/"  (Windows 下为盘符如 "C:")
├─ root_path()        → "/"
├─ parent_path()      → "/a/b"
├─ filename()         → "file.txt"
├─ stem()             → "file"
└─ extension()        → ".txt"
```

拼接类函数语义不同，容易混用：

| 函数 | 底层调用 | `("ab", "cd")` 结果 | 说明 |
| --- | --- | --- | --- |
| `append(p, s)` | `path::append` | `ab/cd` | 插入系统分隔符，用于拼目录 / 文件名 |
| `concat(p, s)` | `path::concat` | `abcd` | 纯字符串拼接，不插分隔符 |
| `remove_filename(p)` | `path::remove_filename` | `a/b/`（输入 `a/b/c.txt`） | **保留尾部分隔符** |
| `replace_filename(p, n)` | `path::replace_filename` | `a/b/d.log` | 替换最后一段 |
| `replace_extension(p, e)` | `path::replace_extension` | `a/b/c.log` | 替换后缀，参数可不带点 |

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/lstdfs/src/lstdfs.cpp
namespace lstdfs {
    int open_lstdfs(lua_State* L);   // 注册 file_info 类、copy_options 枚举与全部函数
}
extern "C" LUALIB_API int luaopen_lstdfs(lua_State* L);
```

在 `core/quanta/src/dynmic.cpp` 中通过 `luaL_requiref(L, "lstdfs", luaopen_lstdfs, 1)` 注册；`open_lstdfs()` 内部通过 `kit_state.register_lib("stdfs", lstdfs)` 把表绑定为 **Lua 全局 `stdfs`**。因此 C 库名是 `lstdfs`，Lua 侧全局表名是 `stdfs`（`require("lstdfs")` 可确保库被加载，见 `script/sandbox.lua`）。

#### 2.1.2 数据结构与枚举

```cpp
struct file_info {
    fspath name;    // 完整路径
    string type;    // 文件类型字符串
};

// 导出为 stdfs.copy_options.<name>
copy_options::none / recursive / copy_symlinks / skip_symlinks /
skip_existing / update_existing / create_symlinks / directories_only /
create_hard_links / overwrite_existing
```

| 枚举值 | 用途 |
| --- | --- |
| `none` | 默认，无特殊选项 |
| `recursive` | 复制目录时递归复制子目录 |
| `skip_symlinks` / `copy_symlinks` / `create_symlinks` | 符号链接处理策略 |
| `skip_existing` / `update_existing` / `overwrite_existing` | 目标已存在时的处理策略 |
| `directories_only` | 只创建目录结构，不复制文件内容 |
| `create_hard_links` | 用硬链接代替复制 |

#### 2.1.3 主要 C++ 函数

```cpp
fspath   lstdfs_absolute(fspath path);                       // absolute()
fspath   lstdfs_current_path();                              // current_path()
fspath   lstdfs_temp_dir();                                  // temp_directory_path()
int      lstdfs_mkdir(lua_State* L, fspath path);            // create_directories()
int      lstdfs_remove(lua_State* L, fspath path, bool rmall);
int      lstdfs_copy(lua_State* L, fspath from, fspath to, copy_options option);
string   get_file_type(fspath path);                         // status().type() → 字符串
int      lstdfs_dir(lua_State* L, fspath path, bool recursive);
int      lstdfs_cleanbytime(lua_State* L, fspath path, fspath ext, uint64_t time);
```

| 函数 | 关键实现 | 说明 |
| --- | --- | --- |
| `lstdfs_mkdir` | `create_directories(path)` | 递归创建多级目录；路径已存在时返回 `false` |
| `lstdfs_remove` | `remove_all(path)`（`rmall=true`）或 `remove(path)` | `rmall=true` 表示递归删除整个目录树 |
| `lstdfs_copy` | `filesystem::copy(from, to, option)` | 可用于目录；`copy_file` 只用于文件 |
| `get_file_type` | `status(path).type()` 的 `switch` | 所有 `stdfs.filetype` 与 `dir().type` 共用 |
| `lstdfs_dir` | `directory_iterator` / `recursive_directory_iterator` | 逐项 `new file_info({path, type})` |
| `lstdfs_cleanbytime` | 见 §1.4 | 只清理双后缀旧文件，返回删除数量 |

### 2.2 Lua 层 API

#### 2.2.1 路径解析与分解

均为 `string → string`，纯词法操作，不访问磁盘。

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `stdfs.absolute(path)` | 路径 | 绝对路径 | `std::filesystem::absolute` |
| `stdfs.current_path()` | 无 | 当前工作目录 | 可被 `chdir` 改变 |
| `stdfs.temp_dir()` | 无 | 系统临时目录 | `temp_directory_path()` |
| `stdfs.root_name(path)` | 路径 | 根名 | Windows 为盘符，POSIX 通常为 `/` |
| `stdfs.root_path(path)` | 路径 | 根路径 | `/a/b` → `/` |
| `stdfs.parent_path(path)` | 路径 | 父路径 | `/a/b/file.txt` → `/a/b` |
| `stdfs.filename(path)` | 路径 | 文件名 | `/a/b/file.txt` → `file.txt` |
| `stdfs.stem(path)` | 路径 | 主文件名 | `file.txt` → `file` |
| `stdfs.extension(path)` | 路径 | 扩展名 | `file.txt` → `.txt`（**带点**） |
| `stdfs.relative_path(path)` | 路径 | 相对路径部分 | `path::relative_path()` |
| `stdfs.relative(path, base)` | 路径、基准路径 | 相对基准的结果 | `std::filesystem::relative` |
| `stdfs.make_preferred(path)` | 路径 | 系统偏好分隔符形式 | Windows 下 `/` → `\` |
| `stdfs.split(path)` | 路径 | 字符串数组 | 按路径组件拆分 |

#### 2.2.2 路径拼接与替换

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `stdfs.append(path, part)` | 路径、追加片段 | 新路径 | 插入系统分隔符 |
| `stdfs.concat(path, part)` | 路径、拼接片段 | 新路径 | 纯字符串拼接，无分隔符 |
| `stdfs.remove_filename(path)` | 路径 | 新路径 | 去掉最后一段，**保留尾部分隔符** |
| `stdfs.replace_filename(path, name)` | 路径、新文件名 | 新路径 | 例：`a/b/c.txt` + `d.log` → `a/b/d.log` |
| `stdfs.replace_extension(path, ext)` | 路径、新扩展名 | 新路径 | 例：`c.txt` + `log` → `c.log`，参数可不带点 |

#### 2.2.3 判定与查询

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `stdfs.exists(path)` | 路径 | `boolean` | 路径是否存在 |
| `stdfs.is_directory(path)` | 路径 | `boolean` | 是否为目录 |
| `stdfs.is_absolute(path)` | 路径 | `boolean` | 是否为绝对路径 |
| `stdfs.filetype(path)` | 路径 | `string` | 见 §1.3 类型表 |
| `stdfs.file_size(path)` | 路径 | `number` | 文件字节数 |
| `stdfs.last_write_time(path)` | 路径 | `number` / `0, errmsg` | 秒级 Unix 时间戳 |

#### 2.2.4 文件系统操作

统一返回 `(true)` 或 `(false, errmsg)`。

| 函数 | 参数 | 说明 |
| --- | --- | --- |
| `stdfs.mkdir(path)` | 路径 | 递归创建多级目录（等同 `mkdir -p`）；已存在返回 `false` |
| `stdfs.chdir(path)` | 路径 | 切换当前工作目录，影响全进程 |
| `stdfs.remove(path, rmall)` | 路径、是否递归 | `rmall=true` 删除整棵目录树，否则只删单个文件 / 空目录 |
| `stdfs.remove_file(path)` | 路径 | 只删除单个文件（不递归） |
| `stdfs.copy(from, to, option)` | 源、目标、`copy_options` | 复制文件或目录，`option` 可省略 |
| `stdfs.copy_file(from, to, option)` | 源、目标、`copy_options` | 只复制文件 |
| `stdfs.rename(old, new)` | 旧路径、新路径 | 重命名 / 移动 |

#### 2.2.5 遍历与批量清理

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `stdfs.dir(path, recursive)` | 路径、是否递归（默认 `false`） | `file_info[]` / `nil, errmsg` | 数组中每项有 `name`（完整路径）与 `type` |
| `stdfs.cleanbytime(path, ext, seconds)` | 根目录、扩展名、陈旧秒数 | 删除数量 / `nil, errmsg` | 递归清理多后缀旧文件，见 §1.4 |

---

## 3. 用法

### 3.1 路径分解与拼接

```lua
local abs = "/data/game/a/b/file.txt"
log_info("{} / {} / {}", stdfs.filename(abs), stdfs.stem(abs), stdfs.extension(abs))
-- file.txt / file / .txt

local dir = stdfs.parent_path(abs)          -- /data/game/a/b
local path = stdfs.append(dir, "note.log")  -- 自动补分隔符
log_info("backup: {}", stdfs.replace_extension(path, "bak"))
```

### 3.2 创建目录与判断存在

`quanta.make_dir()` 的工程实现示范了"先查后建"的模式：

```lua
-- script/basic/basic.lua
function quanta.make_dir(path)
    if not stdfs.dir(path) then
        stdfs.mkdir(path)
    end
end
```

直接创建多级目录并检查返回值：

```lua
local ok, err = stdfs.mkdir("./temp/cache/2026/12")
if not ok then
    log_err("create dir failed: {}", err)
    return
end
```

### 3.3 遍历目录

`dir()` 返回的 `name` 是**完整路径**，取目录名需再套 `filename()`：

```lua
-- server/robot/accord/accord_mgr.lua 的用例扫描模式
local files = stdfs.dir("./cases")
for _, entry in pairs(files or {}) do
    if entry.type == "regular" then
        local name = stdfs.stem(entry.name)
        -- 处理 entry.name 指向的文件
    end
end

-- 递归遍历
local all = stdfs.dir("./data", true)
log_info("total entries: {}", #all)
```

### 3.4 文件复制、改名与删除

```lua
local ok, err = stdfs.copy_file(src, dst, stdfs.copy_options.overwrite_existing)
if not ok then
    log_err("copy failed: {}", err)
    return
end

stdfs.rename(dst, dst .. ".bak")
stdfs.remove_file(dst .. ".bak")     -- 只删文件
stdfs.remove("./temp/old", true)     -- 递归删除整个目录树
```

### 3.5 日志滚动文件清理

`logger.clean()` 的做法（默认清理 7.5 天前的滚动日志）：

```lua
-- script/basic/logger.lua
local log_path = environ.get("QUANTA_LOG_PATH")
local clean_time = env_number("QUANTA_LOG_TIME", 648000)  -- 秒
stdfs.cleanbytime(log_path, ".log", clean_time)
```

只有形如 `app.log.20261212` 的双后缀文件会被清理，当前 `app.log` 不受影响。

### 3.6 热更新中的时间戳探测

`sandbox.lua` 用 `last_write_time` 检测文件是否被修改：

```lua
local node = { fullpath = "./server/test.lua" }
node.time = stdfs.last_write_time(node.fullpath)

-- 每次 tick 比较
local filetime, err = stdfs.last_write_time(node.fullpath)
if filetime == 0 then
    log_err("get_time failed({})", err)   -- 失败返回 0 + 错误
elseif node.time ~= filetime then
    try_load(node)                        -- 文件变化，触发重载
end
```

### 3.7 注意事项

1. **全局表 `stdfs`**：C 库名是 `lstdfs`，注册后 Lua 以全局 `stdfs` 访问；`require("lstdfs")` 只是确保加载。
2. **写操作必须查返回值**：`mkdir` / `copy` / `remove` 等失败时返回 `false, errmsg`，第二个值是 C++ 异常文本，适合打日志。
3. **`mkdir` 已存在返回 `false`**：不是错误，判别目录是否存在请用 `exists()` / `is_directory()`。
4. **`dir().name` 是完整路径**：不是文件名，需要 `filename()` / `stem()` 再解析。
5. **`remove(path, true)` 是递归删除**：会删除整棵目录树且不可恢复，参数务必校验；`chdir` 影响全进程当前目录，测试后要恢复。
6. **`extension()` 带点**：返回 `.log` 而非 `log`；但 `replace_extension()` 的参数可带点也可不带。
7. **`append` 与 `concat` 不同**：前者插分隔符，后者纯拼接，拼路径时别用错。
8. **`cleanbytime` 只认双后缀**：单后缀文件（如 `app.log`）不会被清理，避免误删正在写入的日志。
9. **路径函数不访问磁盘**：`filename` / `stem` / `append` 等是纯词法操作，即使路径不存在也能正常返回；`exists` / `filetype` / `file_size` 才真正查磁盘。
10. **测试参考**：`server/test/basic/stdfs_test.lua` 覆盖路径解析、判定、拼接、目录操作、复制 / 改名 / 删除、`chdir`、`cleanbytime` 辅助等用例。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/lstdfs/src/lstdfs.cpp` | `stdfs` 全局表注册入口；全部路径 / 文件操作函数、`file_info` 类与 `copy_options` 枚举 |
| `extend/lstdfs/lstdfs.lmak`、`lstdfs.mak`、`lstdfs.vcxproj` | 文件系统模块构建配置（lmake / make / MSVC） |
| `extend/luakit/include/lua_function.h` | `variadic_return()` 多返回值约定 |
| `extend/luakit/include/lua_kit.h` | `kit_state::new_class` / `new_enum` / `register_lib` 绑定机制 |
| `core/quanta/src/dynmic.cpp` | 通过 `luaL_requiref(L, "lstdfs", luaopen_lstdfs, 1)` 注册库 |
| `script/sandbox.lua` | `require("lstdfs")`；用 `last_write_time` / `exists` 实现热更新探测 |
| `script/basic/logger.lua` | `cleanbytime()` 清理过期滚动日志 |
| `script/basic/basic.lua` | `quanta.make_dir()`：用 `dir` / `mkdir` 准备目录 |
| `script/driver/lmdb.lua`、`sqlite.lua` | 启动时用 `mkdir` 创建 KVDB 目录 |
| `server/robot/accord/accord_mgr.lua` | 用 `dir` / `stem` 扫描机器人用例，`remove` 删除用例文件 |
| `server/test/basic/stdfs_test.lua` | 文件系统功能测试用例 |
| `server/test/case.lua` | 测试框架用 `absolute` / `append` / `exists` / `remove(path, true)` 管理临时目录 |

**调用链速查**

```text
注册:
  init_quanta()
    └─ dynmic.cpp: luaL_requiref("lstdfs", luaopen_lstdfs)
        └─ open_lstdfs() → register_lib("stdfs") → 全局表 stdfs

路径解析 / 判定:
  stdfs.filename(path) / exists(path) / file_size(path)
    └─ extend/lstdfs/src/lstdfs.cpp : lstdfs_xxx(fspath)
        └─ std::filesystem::path / status / file_size

写操作:
  stdfs.mkdir(path) / copy_file(...) / remove(...)
    └─ lstdfs_xxx(L, ...) → try / catch
        └─ std::filesystem::create_directories / copy_file / remove
        └─ variadic_return(L, ok, err)

遍历与清理:
  stdfs.dir(path, recursive) → directory_iterator → { name, type }[]
  stdfs.cleanbytime(path, ext, seconds)
    └─ recursive_directory_iterator → 过滤双后缀 + 时间 → remove()
```
