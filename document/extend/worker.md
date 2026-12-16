# 多线程 Worker（Worker）

`worker` 是 Quanta 引擎的多线程调度扩展库：允许在同一进程内启动多个独立的 Lua 线程（worker），每个 worker 拥有自己的 Lua 虚拟机与事件循环，通过主线程（master）与 worker 之间、worker 与 worker 之间的 RPC 通信协作。它让 CPU 密集或隔离性要求高的业务可以水平拆分到线程，而不必拆进程。导出为全局表 `worker`（底层库名 `lworker`）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/lworker/src/lworker.cpp` | 注册 `worker` 库，导出调度函数 |
| C++ 调度层 | `extend/lworker/src/scheduler.h` | `scheduler`：worker 管理、RPC 路由、帧驱动 |
| C++ Worker 层 | `extend/lworker/src/worker.h` | `worker`：独立 Lua VM + `std::jthread`、消息循环、env / path |
| Lua 封装层 | `script/feature/scheduler.lua`、`feature/worker.lua` | `quanta.scheduler` 单例：`startup` / `call` / `broadcast`、RPC 分发 |
| Lua 使用层 | `server/worker/wtest.lua`、`script/kernel.lua` | worker 入口示例、按需 `require("lworker")` |
| Lua 测试 | `server/test/feature/worker_test.lua` | master ↔ worker RPC、广播用例 |

---

## 1. 原理

### 1.1 整体链路

每个 worker 是一个独立的 `kit_state`（Lua VM）跑在 `std::jthread` 上，拥有自己的 `quanta` 表，并执行 `quanta.run()` 循环。master 与各 worker 通过无锁缓冲（`mpscbuff`）传递编码后的 RPC 消息，由 `scheduler` 路由。

```mermaid
flowchart LR
    subgraph master 主线程
        A["scheduler.lua: call/broadcast"] --> B["worker.call / broadcast (C)"]
        B --> C["scheduler::encode(): worker_codec 打包"]
        C --> D["目标 worker 的 mpscbuff"]
    end

    subgraph worker 线程
        E["worker::run(): jthread"] --> F["require QUANTA_ENTRY"]
        F --> G["quanta.run() 循环"]
        G --> H["worker::update(): 从 mpscbuff 取消息"]
        H --> I["worker_codec 解包 → on_worker RPC"]
        I --> J["业务处理 → call(master) / broadcast"]
    end

    subgraph 回传
        J --> K["scheduler::call(master)"]
        K --> L["master mpscbuff"]
        L --> M["on_scheduler → thread_mgr:response"]
    end
```

关键设计点：

1. **一个 worker 一个 Lua VM**：`worker` 持有 `kit_state m_lua`，`run()` 中 `require` sandbox 与 entry 脚本，之后循环调用 `quanta.run()` 与 `worker.update()`。
2. **RPC 经无锁队列**：`worker_codec::encode` 在消息前加 4 字节长度；`mpscbuff<WORKER_CAPACITY>`（8MB）缓冲，`update()` 批量取出并按 `<100ms` 时间片处理。
3. **双向通信**：master 用 `worker.call(name, ...)` 调 worker；worker 用 `quanta.call("master", ...)` 回 master；`broadcast` 向所有其他线程广播。
4. **按需加载**：`lworker` 不在静态注册列表，`script/kernel.lua` 在特定条件下 `require("lworker")`。

### 1.2 消息格式与 worker_codec

`worker_codec::encode(L, index, len)`：

- 用 `encode_slice(L, m_buf, index, n)` 把从 index 起的所有 Lua 参数序列化（支持 table / number / string 等）。
- 在前面预留 4 字节写入总长度。
- `read_slice()` 从缓冲读长度 → 得到消息 slice。

`scheduler.lua` 在 C 层消息之外再包了一层 RPC 语义：`session_id, flag(REQ/RES), trace_id, span_id, "master", rpc, ...`。`on_scheduler` / `on_worker` 根据 flag 区分请求 / 响应：REQ 用 `thread_mgr:fork` 分发，RES 用 `thread_mgr:response` 唤醒等待协程。

### 1.3 启动参数与环境变量

`worker::startup(old_envs, new_envs, conf)`：

- 有 `conf` 时：把 `new_envs` 每项转成 `QUANTA_<KEY>` 大写环境变量，执行 `dofile(conf)` 加载配置脚本（可用 `set_env` / `add_path` / `set_path`）。
- 无 `conf` 时：继承 `old_envs`，覆盖 `QUANTA_*`，并设置 `LUA_PATH`。
- 线程内注入 `quanta.thread`（线程名）、`pid`、`tid`、`platform`，以及 `quanta.call` / `thread_up` / `thread_down` / `broadcast` / `stop` / `getenv` / `setenv` / `update` 函数。
- 依次 `require` `QUANTA_SANDBOX` 与 `QUANTA_ENTRY`，然后进入 `while (m_running)` 循环。

### 1.4 容量与超时

| 常量 | 值 | 说明 |
| --- | --- | --- |
| `WORKER_CAPACITY` | 8MB | 每个 worker / scheduler 的 `mpscbuff` 容量 |
| `WORKER_RPC_LEN` | 1MB | 单条 RPC 消息上限，超过返回 `"send data large than 1M!"` |
| 帧处理时间片 | 100ms | `update()` 中单次处理消息的墙钟上限，超时 break |
| check_worker 周期 | 1000ms | `scheduler::update` 每秒检查一次停止的 worker 并清理 |

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/lworker/src/lworker.cpp
namespace lworker {
    static scheduler schedulor;         // 全局单例
    int open_lworker(lua_State* L);
}
extern "C" LUALIB_API int luaopen_lworker(lua_State* L);
```

`open_lworker()` 用 `kit_state(L, true)` 注册 `worker` 表。需在 `script/feature/scheduler.lua` 前加载（由 `kernel.lua` 按需 `require("lworker")`）。

#### 2.1.2 核心类

```cpp
// scheduler.h
class scheduler : public ischeduler {
    void setup(lua_State* L, vstring ns);
    bool thread_up(vstring name, environ_map& envs, vstring conf);
    void thread_down(vstring name);
    void update(uint64_t clock_ms);
    int call(lua_State* L, vstring name, uint8_t* data, size_t data_len);
    int broadcast(lua_State* L);
    void shutdown();
};
// worker.h
class worker {
    void startup(environ_map& old_envs, environ_map& new_envs, vstring conf);
    void run(std::stop_token stoken);
    int call(lua_State* L, uint8_t* data, size_t data_len);
    void update(uint64_t clock_ms);
};
```

| 类 | 说明 |
| --- | --- |
| `scheduler` | 全局单例，管理所有 worker、路由 RPC、帧驱动 |
| `worker` | 单个线程：独立 Lua VM + 消息循环 |
| `worker_codec` | 消息打包（4 字节长度 + 序列化参数） |

### 2.2 Lua 层 API

#### 2.2.1 `worker` 库（C 导出）

| 函数 | 参数 | 说明 |
| --- | --- | --- |
| `worker.setup(ns)` | 命名空间（如 `"quanta"`） | 初始化 scheduler，读取 `quanta` 表配置 |
| `worker.thread_up(name, conf, args)` | 线程名；配置脚本；参数表 | 启动 worker 线程 |
| `worker.thread_down(name)` | 线程名 | 停止指定 worker |
| `worker.call(name, ...)` | 目标线程名；RPC 参数 | 向指定 worker 发消息，返回 bool |
| `worker.broadcast(...)` | 广播参数（末位是线程名） | 向所有 worker 广播 |
| `worker.update(clock_ms)` | 单调毫秒 | 帧驱动，处理收到的消息 |
| `worker.shutdown()` | 无 | 停止所有 worker |

#### 2.2.2 `quanta.scheduler` 封装（`script/feature/scheduler.lua`）

| 方法 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `scheduler:startup(name, entry, params, conf)` | 线程名；入口模块；参数；配置脚本 | 启动结果 | 封装 `worker.thread_up` |
| `scheduler:shutdown(name)` | 线程名 | 无 | 封装 `worker.thread_down` |
| `scheduler:call(name, rpc, ...)` | 目标；RPC 名；参数 | `ok, ...` | 带 session / trace / 超时等待 |
| `scheduler:broadcast(rpc, ...)` | RPC 名；参数 | 无 | 广播 |
| `scheduler:send(name, rpc, ...)` | 目标；RPC 名；参数 | 无 | 不等待响应 |
| `scheduler:thread_name()` | 无 | `string` | 当前线程名 |

> worker 线程侧用 `quanta.call("master", rpc, ...)` 回调 master，`quanta.stop()` 自行停止。

---

## 3. 用法

### 3.1 master 启动 worker 并调用

`server/test/feature/worker_test.lua` 的做法：

```lua
local scheduler = quanta.get("scheduler")

-- 先注册 master 侧 handler（worker 会回 call）
event_mgr:listen_event(self, "test_master_rpc")
function WorkerTest:test_master_rpc(name, a, b, c, d)
    return a + b, c + d
end

-- 启动 worker
scheduler:startup("wtest1", "worker.wtest")

-- 等就绪后调用 worker 的 RPC
thread_mgr:sleep(500)
local ok, res1, res2 = scheduler:call("wtest1", "test_worker_rpc", 1, 2, 3, 4)

-- 广播
scheduler:broadcast("test_worker_bc", "hello from master")
```

### 3.2 worker 入口

`server/worker/wtest.lua` 的模式：

```lua
quanta.startup(function()
    -- 启动时也可再拉起其他 worker
    scheduler:startup("wtest2", "worker.wtest")
end)

-- worker 内注册处理函数，供 master 调用
function Wtest:test_worker_rpc(...)
    -- ...
end

-- 回调 master / 广播
scheduler:call("master", "test_master_rpc", scheduler:thread_name(), 4, 3, 2, 1)
scheduler:broadcast("test_worker_bc", "im worker ...")
```

### 3.3 帧驱动与退出

`script/feature/scheduler.lua` 已接入生命周期：

```lua
update_mgr:attach_frame(self)   -- on_frame → worker.update(clock_ms)
update_mgr:attach_quit(self)    -- on_quit → worker.shutdown()
```

业务通常无需手动调用 `worker.update` / `worker.shutdown`。

### 3.4 注意事项

1. **先 `require("lworker")`**：C 库名是 `lworker`，注册后全局表名是 `worker`；由 `kernel.lua` 按需加载。
2. **handler 必须先注册**：worker 回调 master 的 handler（如 `test_master_rpc`）必须在 worker startup 前用 `event_mgr:listen_event` 注册，否则通知丢失。
3. **单条 RPC ≤1MB**：超过抛 `"send data large than 1M!"`；缓冲满返回 `false, "send buff full!"`。
4. **call 是异步等待**：`scheduler:call` 内部 `thread_mgr:yield`，须在协程中调用；`send` 不等待响应。
5. **热更新需广播**：`scheduler:on_reload` 用 `broadcast("on_reload")` 通知所有 worker。
6. **线程各自加载模块**：每个 worker 是独立 Lua VM，`require` 状态不共享；跨线程只通过 RPC 传数据。
7. **超时与清理**：`update()` 每秒检查已停止的 worker 并回收；worker 自行 `quanta.stop()` 或由 master `shutdown(name)`。
8. **测试参考**：`server/test/feature/worker_test.lua` 覆盖 master ↔ worker RPC 与广播。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/lworker/src/lworker.cpp` | `worker` 库注册入口、调度函数导出 |
| `extend/lworker/src/scheduler.h` | `scheduler`：worker 管理、RPC 路由、帧驱动 |
| `extend/lworker/src/worker.h` | `worker`：独立 Lua VM、`std::jthread`、消息循环、env / path |
| `extend/lworker/lworker.lmak`、`lworker.mak`、`lworker.vcxproj` | worker 模块构建配置 |
| `script/kernel.lua` | 按需 `require("lworker")` |
| `script/feature/scheduler.lua` | `quanta.scheduler`：`startup` / `call` / `broadcast` / 生命周期 |
| `script/feature/worker.lua` | worker 侧辅助封装 |
| `server/worker/wtest.lua` | worker 入口示例（启动、RPC、广播） |
| `server/test/feature/worker_test.lua` | worker 功能测试用例 |

**调用链速查**

```text
master:
  scheduler:startup(name, entry) → worker.thread_up() → worker::startup()
      └─ std::jthread → worker::run() → require(entry) → quanta.run() 循环
  scheduler:call(name, rpc, ...) → worker.call() → scheduler::call()
      └─ worker_codec.encode() → 目标 worker mpscbuff

worker:
  每帧 worker::update() → 从 mpscbuff 取消息 → worker_codec 解包
      └─ on_worker → event_mgr:notify_event(rpc, ...)
  quanta.call("master", ...) → scheduler::call(master) → on_scheduler → thread_mgr:response
```
