# 日志系统（Log）

`log` 是 Quanta 引擎的异步日志扩展库：所有业务日志（`log_info` / `logger.debug` 等）最终都经由它格式化、过滤、分级并写出。核心设计是 **每线程无锁队列 + 后台专用写线程**：业务线程只把格式化后的消息投进无锁队列，由 `log_service` 线程统一落盘，避免 I/O 阻塞业务。库内部用 C++20 `std::format` 做 `{}` 占位格式化，导出为全局表 `log`（底层库名 `lualog`）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/lualog/lualog/lualog.cpp` | 注册 `log` 库、`LOG_LEVEL` / `LOG_FLAG` 枚举、`print` / `format` 与配置函数 |
| C++ 核心层 | `extend/lualog/lualog/logger.h`、`logger.cpp` | 无锁队列、后台写线程、滚动文件、级别 / feature 目标、自定义输出 |
| C++ 基础层 | `extend/luakit/include/lua_codec.h` | `serialize_one()` 用于 table 参数的字符串序列化 |
| Lua 封装层 | `script/basic/logger.lua` | `logger.info` / `logfeature.*` / monitor / filter 等日常接口 |
| Lua 使用层 | `script/sandbox.lua` | `log.option` / `log.display` / `log.filter` 启动配置 |
| Lua 测试 | `server/test/basic/log_test.lua` | `log.format`、级别、monitor、filter 与性能基准 |

---

## 1. 原理

### 1.1 整体链路

日志从 Lua 调用到最后落盘经过四步：Lua 封装层补齐 trace_id / feature / flag → C++ `print` 按 `{}` 占位格式化参数 → `log_agent` 过滤后投入无锁队列 → `log_service` 后台线程出队并按目标写出。

```mermaid
flowchart LR
    A["logger.info(fmt, ...)"] --> B["script/basic/logger.lua<br/>补 trace_id/feature/flag"]
    B --> C["log.print(lvl, flag, tag, trace, feature, fmt, ...)"]
    C --> D["read_args(): 参数转 lua_variant"]
    D --> E["vformat(): {} 占位格式化"]
    E --> F{"is_filter(lvl)?"}
    F -->|被过滤| Z["丢弃，返回 0"]
    F -->|通过| G["log_agent.output() → 无锁队列"]
    G --> H["log_service 后台线程 run()"]
    H --> I{"目标类型"}
    I -->|stdio| J["控制台（按级别着色）"]
    I -->|按级别| K["dest_lvls_ 文件"]
    I -->|按 feature| L["dest_features_ 文件"]
    I -->|自定义| M["custom_output 回调"]
```

关键设计点：

1. **异步无锁**：`log_message_queue` 是大小为 `QUEUE_SIZE = 5120` 的无锁环形队列（atomic head/tail），业务线程 `allocate` + `commit`，后台线程 `peek` + `release`。
2. **每线程 agent**：`log_agent` 是 `thread_local`，持有独立的队列与 filter 位图；`log_service` 是全局单例，attach 所有 agent。
3. **级别过滤前置**：`print` 一进来先 `is_filter(lvl)`，被过滤的级别直接返回，连格式化都不做（`logger.lua` 的 `lprint` 结果用于 monitor）。
4. **默认参数上限 12**：`print` / `format` 用 `make_index_sequence<1..12>` 展开参数，超过 12 个抛 `"args is more than 12!"`。

### 1.2 级别、标志与格式化

`LOG_LEVEL`（数值越大越严重）：

| 枚举 | 值 | Lua 常用别名（logger.lua） |
| --- | --- | --- |
| `LOG_DEBUG` | 1 | `logger.debug` / `trace` |
| `LOG_INFO` | 2 | `logger.info` / `print` / `raw_print` |
| `LOG_DUMP` | 3 | `logger.dump` / `dump` |
| `LOG_WARN` | 4 | `logger.warn` / `warn` / `raw_warn` |
| `LOG_ERROR` | 5 | `logger.err` / `error` / `raw_error` |
| `LOG_FATAL` | 6 | `logger.fatal` / `fatal` |

`LOG_FLAG`（可位或组合）：`NULL = 0`、`FORMAT = 1`（table 参数做序列化）、`PRETTY = 2`（pretty 序列化）、`MONITOR = 4`（触发 monitor 回调）。

`log.format(fmt, ...)` 用 C++20 `std::format` 的 `{}` 占位符（不是 `%s`）。`read_args()` 把各 Lua 类型转成 `lua_variant`（整数 / 浮点 / 字符串）：nil / thread / function / userdata 转成对应字面串；table 在带 `FORMAT` 标志时走 `serialize_one()` 序列化，否则输出 `table(地址)`。

> `log.print` 返回两个值：`(monitor_msg, output_ok)`。非 MONITOR 时第一个是 `nil`；第二个是 `log_agent.output()` 的结果。`logger.lua` 用第一个值驱动 `monitor:collect_log()`。

### 1.3 目标与滚动

`log_service` 维护三类输出目标：

| 目标 | 注册函数 | 说明 |
| --- | --- | --- |
| 标准输出 | 默认 `std_dest_` | `daemon(true)` 时关闭（`log_std_ = !status`）；按 `level_colors` 着色 |
| 按级别 | `add_lvl_dest(lv)` / `del_lvl_dest(lv)` | `dest_lvls_`：某级别及以上的消息写到独立文件 |
| 按 feature | `add_dest(feature)` / `add_file_dest(feature, fname)` / `del_dest(feature)` | `dest_features_`：带 feature 名的日志分文件 |
| 自定义 | `lualog_set_logger(custom_output)`（C API） | C++ 侧设置回调，签名 `void(const char* msg, size_t len, int level)` |

`option(log_path, service, index)` 设置日志根目录与服务名 / 实例号，`build_path()` 据此拼路径。滚动类型 `rolling_type`：`HOURLY = 0` / `DAILY = 1`（默认 DAILY），由 `rolling_hourly` / `rolling_daily` 的 `eval()` 判定是否换文件。`set_max_line(100000)` 控制单文件最大行数。

### 1.4 Lua 封装层

`script/basic/logger.lua` 是日常使用的接口，`LOG_OPTIONS` 表把级别映射到函数名与 flag：

| 级别 | 函数 | flag | 系统函数替换 |
| --- | --- | --- | --- |
| FATAL | `logger.fatal` | FORMAT | `fatal` |
| DEBUG | `logger.debug` | FORMAT | `trace` |
| INFO | `logger.info` | NULL | `print` / `raw_print` |
| WARN | `logger.warn` | FORMAT | `warn` / `raw_warn` |
| ERROR | `logger.err` | FORMAT | `error` / `raw_error` |
| DUMP | `logger.dump` | FORMAT \| PRETTY | `dump` / `raw_dump` |

它同时提供：

- `logger.add_monitor(mon, lvl)` / `remove_monitor(mon)`：注册监视器，`collect_log(msg, lvl_name)` 回调（需带 MONITOR flag）。
- `logger.filter(level)`：设置过滤级别（≥ level 的保留），内部对每级调 `log.filter(lvl, on)`。
- `logfeature.xxx(feature)`：返回带 feature 名的日志函数（如 `logfeature.debug("mod")`）。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/lualog/lualog/lualog.cpp
namespace logger {
    int open_lualog(lua_State* L);
}
extern "C" {
    LUALIB_API int luaopen_lualog(lua_State* L);
    LUALIB_API void lualog_set_logger(custom_output fn);  // 设置自定义输出回调
}
```

`open_lualog()` 注册 `log` 表与两组枚举；`register_lib("log", ...)` 设为全局。与其他库不同，`lualog` 在 `script/sandbox.lua` 中 `require("lualog")` 加载（早于业务脚本）。

#### 2.1.2 核心类与常量

```cpp
// extend/lualog/lualog/logger.h
enum class log_level : uint8_t { LOG_DEBUG=1, LOG_INFO, LOG_DUMP, LOG_WARN, LOG_ERROR, LOG_FATAL };
enum class rolling_type : uint8_t { HOURLY=0, DAILY=1 };

const size_t RESERVED_SLOTS = 512;
const size_t QUEUE_SIZE     = 5120;   // 无锁队列容量
const size_t MAX_LINE       = 100000; // 单文件最大行数

class log_agent {                      // thread_local，业务侧
    bool is_filter(log_level lvl);
    bool output(log_level lvl, sstring&& msg, cpchar tag, cpchar feature, cpchar trace_id);
};
class log_service {                    // 全局单例，后台线程
    bool option(fspath log_path, cpchar service, cpchar index);
    bool add_dest(cpchar feature);
    bool add_lvl_dest(size_t log_lvl);
    bool add_file_dest(cpchar feature, cpchar fname);
    void set_max_line(size_t max_line);
    void set_rolling_type(rolling_type type);
    void daemon(bool status);
    void set_custom_output(custom_output fn);
};
```

### 2.2 Lua 层 API

#### 2.2.1 `log` 库（C 导出）

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `log.print(lvl, flag, tag, trace_id, feature, fmt, ...)` | 级别；标志；标签；trace_id；feature；格式串；≤12 个参数 | `monitor_msg, output_ok` | 底层输出函数，业务一般不直接调用 |
| `log.format(fmt, ...)` | 格式串；≤12 个参数 | 格式化字符串 | `{}` 占位；table 自动序列化 |
| `log.option(log_path, service, index)` | 日志目录；服务名；实例号 | `boolean` | 设置输出路径与服务标识 |
| `log.display()` | 无 | 无 | `agent.attach(service)`，启动输出 |
| `log.daemon(status)` | boolean | 无 | daemon 模式（关闭标准输出） |
| `log.filter(lvl, on)` | 级别；开关 | 无 | 设置某级别是否输出 |
| `log.is_filter(lvl)` | 级别 | `boolean` | `true` 表示该级别**被过滤** |
| `log.set_max_line(line)` | 行数 | 无 | 单文件最大行数 |
| `log.set_rolling_type(type)` | `HOURLY` / `DAILY` | 无 | 滚动周期 |
| `log.add_lvl_dest(lv)` / `del_lvl_dest(lv)` | 级别 | `boolean` / 无 | 增删按级别的输出目标 |
| `log.add_dest(feature)` / `del_dest(feature)` | feature 名 | `boolean` / 无 | 增删按 feature 的输出目标 |
| `log.add_file_dest(feature, fname)` | feature 名；文件名 | `boolean` | 指定文件名的 feature 目标 |

#### 2.2.2 枚举

| 枚举表 | 值 |
| --- | --- |
| `log.LOG_LEVEL` | `INFO`、`WARN`、`DUMP`、`DEBUG`、`ERROR`、`FATAL` |
| `log.LOG_FLAG` | `NULL`、`FORMAT`、`PRETTY`、`MONITOR` |

#### 2.2.3 `logger` 封装（`script/basic/logger.lua`）

| 函数 | 说明 |
| --- | --- |
| `logger.debug/info/warn/err/fatal/dump(fmt, ...)` | 各级别日志；同时替换全局 `trace` / `print` / `warn` / `error` 等函数 |
| `logger.filter(level)` | 设置过滤级别（≥ level 保留） |
| `logger.add_monitor(mon, lvl)` / `remove_monitor(mon)` | 增删日志监视器 |
| `logfeature.<lvl>(feature)` | 返回带 feature 名的日志函数 |

---

## 3. 用法

### 3.1 日常日志（经 Lua 封装）

```lua
-- logger.lua 已在 sandbox 中加载，全局可直接使用
log_info("player {} login, level = {}", player_id, level)
logger.debug("cost = {} ms", cost)
logger.warn("retry {} times", 3)

-- table 自动序列化（logger.dump 带 FORMAT|PRETTY）
logger.dump("config: {}", { name = "test", items = { 1, 2, 3 } })
```

### 3.2 格式化字符串

```lua
local s = log.format("val={}", 42)              -- "val=42"
local s2 = log.format("{}/{}/{}", 1, "s", 3.5)  -- "1/s/3.5"
local s3 = log.format("t={}", { a = 1 })        -- table 序列化
```

> 使用 `{}` 占位符，不支持 `%s` / `%d`。参数最多 12 个。

### 3.3 启动配置（sandbox 中的实际顺序）

```lua
-- script/sandbox.lua
require("lualog")
log.option(quanta.getenv("QUANTA_LOG_PATH"), quanta.service, quanta.index)
log.display()
log.filter(log.LOG_LEVEL.INFO)
log.set_max_line(environ.number("QUANTA_LOG_LINE", 100000))
log.set_rolling_type(environ.number("QUANTA_LOG_ROLL", 0))
```

### 3.4 feature 日志与 monitor

```lua
local ldebug = logfeature.debug("my_module")
ldebug("detail: {}", value)          -- 写到 my_module 对应的目标

local mon = { count = 0 }
function mon:collect_log(msg, lvl_name) self.count = self.count + 1 end
logger.add_monitor(mon, log.LOG_LEVEL.INFO)
log_info("watched")                  -- 触发 mon:collect_log
logger.remove_monitor(mon)
```

### 3.5 注意事项

1. **C 库名 `lualog`、全局表 `log`**：日常日志用 `logger.*` / `log_info` 等封装（`script/basic/logger.lua`），它们统一走 `log.print`。
2. **`{}` 占位符**：用 C++20 `std::format` 风格，不是 `string.format` 的 `%s`；参数上限 12 个。
3. **INFO 不带 FORMAT**：`log.LOG_FLAG.NULL` 下 table 参数只输出 `table(地址)`；要序列化 table 用 `logger.dump` 或 `log.format`。
4. **`is_filter` 语义反直觉**：返回 `true` 表示该级别**被过滤**（不输出）。
5. **十六进制 / 二进制结果注意复用缓冲**：`log.format` 的 table 序列化用线程级 `llbuf`，结果字符串应及时使用。
6. **monitor 需 MONITOR flag**：`logger.lua` 在检测到某级别注册了 monitor 时自动加上该 flag；直接调 `log.print` 则不触发。
7. **异步落盘**：`print` 返回时消息只是入队，由后台线程写出；进程异常退出可能丢失队列尾部日志（可 `sync` 由 C++ 侧 flush）。
8. **测试参考**：`server/test/basic/log_test.lua` 覆盖格式化、级别、feature、monitor、filter 与 `log.format` vs `string.format` 性能基准。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/lualog/lualog/lualog.cpp` | `log` 库注册入口、`print` / `format` 与配置函数、`LOG_LEVEL` / `LOG_FLAG` 枚举 |
| `extend/lualog/lualog/logger.h`、`logger.cpp` | 无锁队列、后台写线程、滚动文件、级别 / feature 目标、自定义输出 |
| `extend/luakit/include/lua_codec.h` | `serialize_one()` 用于 table 参数序列化 |
| `script/sandbox.lua` | `require("lualog")`、`log.option` / `log.display` 启动配置 |
| `script/basic/logger.lua` | `logger.*` / `logfeature.*` / monitor / filter 日常封装 |
| `script/basic/basic.lua` | 全局 `log_info` / `log_debug` 等函数来源 |
| `server/test/basic/log_test.lua` | 日志功能与性能测试 |

**调用链速查**

```text
log_info(...) / logger.info(...)
  └─ script/basic/logger.lua: logger_output()
      └─ log.print(lvl, flag, tag, trace, feature, fmt, ...)
          └─ read_args() + vformat() → 格式化字符串
          └─ log_agent.output() → log_message_queue (无锁队列5120)
              └─ log_service::run() 后台线程
                  ├─ stdio_dest（控制台着色）
                  ├─ dest_lvls_ / dest_features_（滚动文件）
                  └─ custom_output 回调
```
