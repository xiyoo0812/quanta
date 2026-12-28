# 程序入口（Quanta）

`quanta` 是 Quanta 引擎的 C++ 程序入口：负责进程启动、配置加载、Lua 环境初始化、全局 `quanta` 表构建、signal / daemon 处理，以及驱动 Lua 主循环。service 可执行文件（`gateway` / `login` / `lobby` 等）共用这份入口，通过启动参数与环境变量（`QUANTA_ENTRY` / `QUANTA_SANDBOX`）决定加载哪个业务入口。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| 程序入口 | `core/quanta/src/main.cpp` | `main()`：创建 `quanta_app`、`setup` + `run`；Windows 下含 minidump |
| 核心类 | `core/quanta/src/quanta.h`、`quanta.cpp` | `quanta_app`：加载 / 初始化 / 主循环 / signal / 环境变量 |
| 库注册 | `core/quanta/src/dynmic.cpp` | `luaL_requiref` 静态注册 ljson / luapb / luabus / luadb / ltimer / lstdfs 等库 |
| Lua 入口 | `script/kernel.lua` | `quanta.startup(entry)`、`quanta.run` 主循环、各子系统初始化 |
| 服务入口 | `server/*.lua` | 各服务的 `quanta.startup(...)` 调用入口 |

---

## 1. 原理

### 1.1 启动链路

从 `main()` 到业务运行经过：C++ 创建 `quanta_app` → `setup()`（建 Lua VM + 加载配置 + 初始化）→ `init()`（构建全局 `quanta` 表、加载 sandbox 与入口）→ `run()`（循环调用 Lua `quanta.run`）。

```mermaid
flowchart TD
    A["main(argc, argv)"] --> B["quanta_app.setup()"]
    B --> C["new kit_state() → init_luakit"]
    B --> D["init_quanta() → luaL_requiref 注册 C 库"]
    B --> E["load(argc, argv): 解析参数 + dofile(配置脚本)"]
    B --> F["init(): 构建全局 quanta 表"]
    F --> G{"QUANTA_SANDBOX?"}
    G -->|有| H["require sandbox"]
    G -->|无| I["require QUANTA_ENTRY"]
    H --> I
    I --> J["业务 quanta.startup(entry) → quanta.main() + 入口函数"]
    J --> K["quanta_app.run(): while quanta.run() → quanta.call()"]
```

关键设计点：

1. **C++ 与 Lua 双层入口**：C++ 侧 `main` / `quanta_app` 负责进程与 VM，Lua 侧 `quanta.startup(entry)` 负责业务初始化，`quanta.run()` 是每帧回调。
2. **配置先于初始化**：`load()` 先解析 `--key=value` 启动参数覆盖环境变量，再 `dofile(argv[1])` 执行 Lua 配置脚本（可在其中 `set_env` / `add_path`）。
3. **静态注册的 C 库**：`init_quanta()`（`dynmic.cpp`）用 `luaL_requiref` 注册 ljson / luapb / lsmdb / luatls / lualog / luabus / luadb / ltimer / lstdfs / luazip / lworker，因此这些库无需业务 `require`。
4. **signal 位掩码**：`set_signal(n)` 用 `1 << n` 置位，`quanta.get_signal()` 读取；`register_signal` / `ignore_signal` / `default_signal` 管理信号处理。

### 1.2 `quanta_app::load` 参数解析

- `argv[1]` 是 Lua 配置文件路径，用 `dofile` 执行。
- 形如 `--xxx=value` 的参数（`argvi.find("=")`）转成 `QUANTA_XXX` 大写环境变量（去掉前 2 个字符），覆盖已有值。
- 注入全局 `platform`、`set_env`、`add_path`、`set_path` 供配置脚本使用。

### 1.3 全局 `quanta` 表

`init()` 构建并注入：

| 类别 | 字段 / 函数 |
| --- | --- |
| 基本信息 | `pid`、`master = true`、`thread = "quanta"`、`tid`、`platform`、`environs`（环境变量表） |
| 环境 | `getenv`、`setenv`、`daemon` |
| 信号 | `get_signal`、`set_signal`、`ignore_signal`、`default_signal`、`register_signal` |
| 生命周期 | `stop`（删除 g_app）、`run`（由 kernel.lua 覆盖为帧函数） |

`sandbox` 与 `entry` 分别由 `QUANTA_SANDBOX` / `QUANTA_ENTRY` 指定，先 `require sandbox`，再 `require entry`。

### 1.4 Lua 侧启动与主循环

`script/kernel.lua`：

- `quanta.startup(entry)`：初始化时钟（`quanta.now_ms` / `clock_ms` / `now`）、随机种子，调用 `quanta.main()`，再 `qxpcall(entry, ...)` 执行业务入口。
- `quanta.main()`：依次 `init_library()`（thread_mgr / event_mgr / config_mgr / timer_mgr）、`init_mainloop()`（environ / logger / service / update_mgr，master 额外 signal / scheduler）、`init_network()`（创建 socket_mgr、加载 protobuf_mgr）、`init_discover()`（服务发现）。
- `quanta.run`：包装 `run_frame()`——`socket_mgr:wait(clock_ms, 10)` → `update_mgr:update()` → 慢帧告警。

每帧调用链见 §1.5。

### 1.5 daemon 与 Windows minidump

- `daemon()`（POSIX）：`fork` + `setsid` + `umask(0)` + 重定向标准流到 `/dev/null`。
- `check_input()`（Windows）：检测键盘输入，执行 `quanta.console(key)`（控制台命令）。
- `CMiniDump`（Windows）：`SetUnhandledExceptionFilter` 捕获未处理异常，写出时间戳命名的 `.dmp` 文件。

---

## 2. API

### 2.1 C++ API

#### 2.1.1 `quanta_app`

```cpp
// core/quanta/src/quanta.h
class quanta_app final {
    void run();                                   // 主循环
    bool step();                                  // 单步（供宿主驱动）
    bool init();
    bool load(int argc, cpchar argv[]);
    void set_signal(uint32_t n, bool b = true);
    void add_path(cpchar field, cpchar path);
    void set_env(cpchar key, cpchar value, int over = 0);
    bool setup(int argc, cpchar argv[], lua_State* L = nullptr);
    luakit::kit_state* state();
    lua_State* L();
    sstring last_error();
};
extern quanta_app* g_app;
```

| 方法 | 说明 |
| --- | --- |
| `setup` | 建 `kit_state`（可复用现有 `L`）、设 `g_app`、srand、执行 `load && init` |
| `load` | 解析启动参数、执行配置脚本、注入配置期全局函数 |
| `init` | 构建全局 `quanta` 表、加载 sandbox / entry |
| `run` / `step` | 循环 / 单步调用 Lua `quanta.run` |
| `set_signal` / `get_signal` | 信号位掩码操作 |

#### 2.1.2 `init_quanta`（dynmic.cpp）

```cpp
// core/quanta/src/dynmic.cpp
LUALIB_API quanta_app* init_quanta(lua_State* L, int argc, cpchar argv[]);
LUALIB_API bool run_quanta(quanta_app* app);
LUALIB_API void stop_quanta(quanta_app* app);
LUALIB_API cpchar last_error();
```

供嵌入场景（非 `main`）使用：`init_quanta` 先 `luaL_register_quantalibs` 注册 C 库，再 `setup`；`run_quanta` 调 `step`；`stop_quanta` 发 SIGTERM 并循环 step 直到退出。

### 2.2 Lua 层 API

#### 2.2.1 全局 `quanta` 表

见 §1.3 表格。常用：

```lua
local pid = quanta.pid
local host = luabus.host()
quanta.set_signal(signal_number, true)
quanta.stop()
```

#### 2.2.2 `script/kernel.lua` 的启动接口

| 函数 | 说明 |
| --- | --- |
| `quanta.startup(entry)` | 业务启动入口：初始化时钟 / 随机种子 → `quanta.main()` → `qxpcall(entry)` |
| `quanta.main()` | 初始化基础库 / 主循环 / 网络 / 服务发现 |
| `quanta.run` | 每帧回调（由 C++ `run()` 循环调用） |
| `quanta.console(key)` | Windows 控制台命令（由 `check_input` 触发） |

---

## 3. 用法

### 3.1 服务入口

`server/*.lua` 的典型模式：

```lua
-- server/lobby.lua
import("kernel.lua")
import("lobby/lobby_mgr.lua")

quanta.startup(function()
    quanta.lobby_mgr = LobbyMgr()
    quanta.lobby_mgr:setup()
end)
```

### 3.2 启动参数与环境变量

```bash
# argv[1] 是配置脚本；--key=value 覆盖 QUANTA_KEY
./quanta ./server/config/lobby.lua --entry=lobby --thread=1
```

Lua 侧读取：

```lua
local entry = environ.get("QUANTA_ENTRY", "lobby")
local max_conn = environ.number("QUANTA_MAX_CONN", 64)
```

### 3.3 主循环与子系统

`kernel.lua` 的初始化顺序（业务一般无需干预）：

```lua
function quanta.main()
    init_library()      -- thread_mgr / event_mgr / config_mgr / timer_mgr
    init_mainloop()     -- environ / logger / service / update_mgr / signal / scheduler
    init_network()      -- socket_mgr / protobuf_mgr
    init_discover()     -- center_agent / router_mgr
end
```

### 3.4 信号与退出

```lua
quanta.register_signal(signo)
quanta.ignore_signal(signo)
-- 业务收到信号后由 update_mgr / signal 模块驱动退出
quanta.stop()          -- 直接结束（删除 g_app）
```

### 3.5 嵌入模式（C++ 宿主）

```cpp
quanta_app* app = init_quanta(L, argc, argv);   // 注册 C 库 + setup
while (run_quanta(app)) { /* 宿主自行驱动 */ }
stop_quanta(app);                              // 发 SIGTERM 并 step 到退出
const char* err = last_error();                // 启动错误
```

### 3.6 注意事项

1. **C++ 主循环调 Lua `quanta.run`**：不是 C++ 直接跑逻辑，所有业务在 Lua 每帧函数中执行；阻塞会拖慢整个进程。
2. **`quanta.run` 被 kernel.lua 覆盖**：C++ `init()` 注入的 `quanta` 表最初没有 `run`，由 `kernel.lua` 定义后才开始循环——因此 entry 必须先加载 kernel.lua。
3. **配置脚本先执行**：`argv[1]` 的 Lua 配置在 `require entry` 前执行，环境变量（`set_env`）与路径（`add_path`）在此设置。
4. **C 库静态注册**：ljson / luapb / luabus / luadb / ltimer / lstdfs 等已由 `dynmic.cpp` 注册，无需（也不应）重复 `require`；`luakit` 为头文件库，随 `kit_state` 注入。
5. **`QUANTA_ENTRY` 必须设置**：未设置时 `init()` 报 `"entry not found"` 并启动失败。
6. **`step()` 用于嵌入**：单步执行一帧，配合 `run_quanta` 由宿主控制节奏。
7. **Windows minidump**：`main.cpp` 全局 `g_minidump` 捕获异常写 `.dmp`，便于崩溃分析。
8. **测试参考**：入口链路见 `server/test.lua`（测试入口）与 `script/kernel.lua`。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `core/quanta/src/main.cpp` | `main()`、`CMiniDump`（Windows） |
| `core/quanta/src/quanta.h`、`quanta.cpp` | `quanta_app`：加载 / 初始化 / 主循环 / signal / daemon |
| `core/quanta/src/dynmic.cpp` | `init_quanta` / `run_quanta` / `stop_quanta`、C 库静态注册 |
| `script/kernel.lua` | `quanta.startup` / `quanta.main` / `quanta.run`、子系统初始化 |
| `server/*.lua` | 各服务的 `quanta.startup(entry)` 入口 |
| `server/test.lua` | 测试入口 |
| `core/quanta/quanta.vcxproj`、`quanta.mak`、`quanta.lmak` | quanta 程序构建配置 |

**调用链速查**

```text
main(argc, argv)
  └─ quanta_app.setup()
      ├─ kit_state() → init_luakit()
      ├─ init_quanta() → luaL_requiref × 11（静态 C 库）
      ├─ load(): --key=value → QUANTA_KEY；dofile(argv[1])
      └─ init(): 构建全局 quanta 表 → require(QUANTA_SANDBOX) → require(QUANTA_ENTRY)
  └─ run(): while quanta.run() → quanta.call()
      └─ kernel.lua run_frame()
          ├─ socket_mgr:wait(clock_ms, 10)
          └─ update_mgr:update(now_ms, clock_ms, master)

启动链: server/xxx.lua → quanta.startup(entry) → quanta.main() → 业务入口
```
