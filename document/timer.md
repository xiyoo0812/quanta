# 定时器（Timer）

定时器是 Quanta 引擎最基础的时序组件：网络事件、帧更新、业务倒计时、心跳检测、机器人行为等都依赖它。本文按 **原理 → API → 用法 → 文件引用参考** 四部分说明，覆盖 C++ 底层时间轮与 Lua 业务层封装。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/ltimer/src/ltimer.cpp` | 分层时间轮、定时器节点管理，导出 `timer` 库 |
| Lua 内核层 | `script/kernel/timer_mgr.lua` | 帧驱动、精度对齐、回调分发 |
| Lua 封装层 | `script/feature/timer.lua` | 面向对象 Timer，自动释放 |

---

## 1. 原理

### 1.1 整体链路

定时器不是“系统闹钟”，而是由**主循环驱动的逻辑时钟**。每一帧，C++ 主循环取单调时间并调用 `update_mgr.update()`，其中 `timer_mgr` 作为帧订阅者被调用，把累计的毫秒数换算成 tick 后推进 C++ 时间轮；时间轮返回本 tick 到期的定时器 ID，Lua 层再以协程方式执行对应回调。

```mermaid
sequenceDiagram
    participant Main as quanta.run() 主循环
    participant Update as update_mgr
    participant Mgr as timer_mgr (Lua)
    participant Wheel as timer 时间轮 (C++)
    participant Co as thread_mgr 协程

    Main->>Update: update(now_ms, clock_ms)
    Update->>Mgr: on_frame(clock_ms)
    Mgr->>Wheel: timer.update(经过的 tick 数)
    Wheel-->>Mgr: [timer_id, 是否继续, ...]
    loop 每个到期定时器
        Mgr->>Co: fork(回调, 流逝毫秒, 自定义参数...)
    end
```

关键设计点：

1. **单线程驱动**：定时器状态只在所属线程内维护，无需加锁（`thread_local`）。
2. **逻辑时间**：所有注册、取消、改周期都基于单调时钟 `timer.clock_ms()`，不受系统时间调整影响。
3. **回调协程化**：回调通过 `thread_mgr:fork()` 派发，内部可在回调中 `yield`（如 `thread_mgr:sleep`、RPC 等待），不会阻塞帧循环。

### 1.2 C++ 分层时间轮

`ltimer` 使用类似 skynet 的**分层时间轮（hierarchical timing wheel）**，以 tick 为最小单位：

```text
#define TIME_NEAR_SHIFT  8   // 近轮 2^8 = 256 个槽
#define TIME_LEVEL_SHIFT 6   // 每级 2^6 = 64 个槽
TIME_NEAR = 256, TIME_LEVEL = 64, 共 4 级 level
```

- `nears[256]`：当前时间附近的槽，每次 tick 只扫描当前槽。
- `t[4][64]`：四级未来轮，跨度逐级放大，总覆盖约 `2^(8+6*4) = 2^32` 个 tick。
- 节点只做**懒删除**：取消或改周期时设置 `invalid = true`，从 `handles` 索引中移除，实际槽位等到期扫描时跳过。
- `handles` 仅保存**重复定时器**（`times != 1 && times != 0`），一次性定时器不入索引。

一次 tick 由两个动作组成：

```mermaid
flowchart LR
    A["execute(): 扫描 nears[time & 255]"] --> B["跳过 invalid 节点"]
    B --> C{"times > 0 时递减"}
    C --> D["返回 (timer_id, 0=结束/1=继续)"]
    D --> E{"times != 0 ?"}
    E -->|是| F["expire += period，重新 add_node"]
    E -->|否| G["remove(timer_id) 清理索引"]
    A --> H["shift(): time++"]
    H --> I{"跨轮边界?"}
    I -->|是| J["move_list() 把下一级节点降轮"]
```

`shift()` 每增加 1 个 tick 检查是否跨越当前轮边界：跨越时把上一级对应槽中的节点重新 `add_node()` 降级到更近的轮中。这样插入和删除都是 O(1)，每次 tick 只处理当前槽，适合大量定时器场景。

### 1.3 tick 与精度

Lua 层定义 `TIMER_ACCURYACY = 20`（源码中拼写如此），即 **1 tick = 20 ms**。所有毫秒参数在注册时整除 20 转成 tick：

```lua
local escape_ms = clock_ms - self.last_ms + self.escape_ms
if escape_ms >= TIMER_ACCURYACY then
    self.last_ms = clock_ms
    self.escape_ms = escape_ms % TIMER_ACCURYACY  -- 保留不足 20ms 的余量
    local timers = ltupdate(escape_ms // TIMER_ACCURYACY)
    ...
end
```

因此：

- 定时精度为 **20 ms**，小于 20 ms 的周期会被换算为 0 并拒绝注册。
- 余数 `escape_ms` 会累积到下一帧，避免长期漂移。
- `register` 中还会做一次补偿：`interval = interval + (reg_ms - self.last_ms)`，抵消帧起始时间与注册时刻之间的误差。

### 1.4 `times` 的语义

| `times` | 含义 | 是否进入 `handles` | 到期后 |
| --- | --- | --- | --- |
| `1`（或 C 边界的 `0`） | 一次性 | 否 | 触发一次并结束 |
| `-1` | 无限循环 | 是 | `expire += period` 后重新入轮 |
| `> 1` | 有限次数 | 是 | 逐次递减，减到 0 结束 |

C 层 `timer_insert()` 会把 `times == 0` 归一为 `1`。Lua 层 `once` 使用 `1`，`loop` 使用 `-1`。

### 1.5 回调参数与调度

`TimerMgr:trigger()` 会把回调的第一个参数改写为**距上次触发实际流逝的毫秒数**，其余注册时传入的可变参数原样透传：

```lua
args[1] = clock_ms - handle.last
thread_mgr:fork(handle.cb, nil, table.unpack(args))
handle.last = clock_ms
```

由于使用 `fork`，回调在协程池中执行并受 `qxpcall` 保护：单个回调抛错不会影响时间轮或其他定时器。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/ltimer/src/ltimer.cpp
int open_ltimer(lua_State* L);                      // 创建并注册 timer 表
extern "C" LUALIB_API int luaopen_ltimer(lua_State* L);
```

在 `core/quanta/src/dynmic.cpp` 中通过 `luaL_requiref(L, "ltimer", luaopen_ltimer, 1)` 注册；Lua 侧由 `script/kernel.lua` 中的 `require("ltimer")` 加载。

#### 2.1.2 时间轮内部方法

```cpp
class lua_timer {
public:
    void insert(size_t timer_id, size_t escape, size_t period, int64_t times);
    void remove(size_t timer_id);
    void change(size_t timer_id, size_t period);
    std::vector<size_t> update(size_t elapse);
};
```

| 方法 | 参数 | 说明 |
| --- | --- | --- |
| `insert` | `timer_id` 唯一 ID；`escape` 首次触发的 tick 延迟；`period` 重复周期（tick）；`times` 触发次数 | 先执行 `remove(timer_id)` 去重，再计算 `expire = time + escape` 并入轮；仅重复定时器登记到 `handles` |
| `remove` | `timer_id` | 对已登记节点标记 `invalid` 并从 `handles` 删除（懒删除） |
| `change` | `timer_id`；`period` 新周期（tick） | **仅对 `times < 0` 的循环定时器生效**；旧节点失效，新节点从当前 tick 起按新周期计时 |
| `update` | `elapse` 要推进的 tick 数 | 每个 tick 执行 `execute()` + `shift()`，返回扁平数组 `[id1, flag1, id2, flag2, ...]`，`flag=0` 表示本次为最后一次触发，`1` 表示还会继续 |

> 时间轮实例为 `thread_local lua_timer thread_timer`，每个线程拥有独立实例。

#### 2.1.3 导出给 Lua 的 C 函数

| 函数 | C 签名 | 说明 |
| --- | --- | --- |
| `timer.insert` | `void timer_insert(size_t id, size_t escape, size_t period, int64_t times)` | `times == 0` 归一为 `1` |
| `timer.update` | `integer_vector timer_update(size_t elapse)` | 推进时间轮并返回到期列表 |
| `timer.remove` | `void timer_remove(size_t timer_id)` | 取消定时器 |
| `timer.change` | `void timer_change(size_t timer_id, size_t period)` | 修改循环定时器周期 |
| `timer.time` | `int timer_time(lua_State* L)` | 返回 `now_ms, steady_ms` 两个值 |

#### 2.1.4 时间基础函数（luakit / `lua_time.h`）

| 函数 | 时钟来源 | 单位 |
| --- | --- | --- |
| `timer.now()` | `system_clock` | 秒（Unix 时间戳） |
| `timer.now_ms()` | `system_clock` | 毫秒 |
| `timer.now_cs()` | `system_clock` | 微秒（源码命名 cs，实际为 microseconds） |
| `timer.now_ns()` | `system_clock` | 纳秒 |
| `timer.clock()` | `steady_clock` | 秒（单调） |
| `timer.clock_ms()` | `steady_clock` | 毫秒（单调，帧驱动使用） |
| `timer.time()` | 两者 | 返回 `now_ms, steady_ms` |
| `timer.sleep(ms)` | `std::this_thread::sleep_for` | 毫秒，阻塞当前线程 |

### 2.2 Lua 层 API

#### 2.2.1 `timer` 库（C 导出，见上表）

典型用法：

```lua
local now_ms, steady_ms = timer.time()   -- 墙上时间 / 单调时间
local clock_ms = timer.clock_ms()        -- 帧驱动、计时用
```

#### 2.2.2 `TimerMgr`（`script/kernel/timer_mgr.lua`）

单例，通过 `quanta.get("timer_mgr")` 获取。

| 方法 | 参数 | 返回值 | 说明 |
| --- | --- | --- | --- |
| `once(period, cb, ...)` | `period` 毫秒；`cb` 回调；`...` 透传参数 | `timer_id` | 触发一次 |
| `loop(period, cb, ...)` | 同上 | `timer_id` | 无限循环 |
| `register(interval, period_ms, times, cb, ...)` | `interval` 首次延迟（毫秒）；`period_ms` 周期（毫秒）；`times` 次数 | `timer_id` / `nil` | 通用注册；`period_ms < 20` 时报错返回 `nil` |
| `unregister(timer_id)` | 定时器 ID | 无 | 取消并清理回调 |
| `change_period(timer_id, period_ms)` | 定时器 ID；新周期（毫秒） | 无 | 仅对循环定时器有效 |
| `on_frame(clock_ms)` | 单调毫秒 | 无 | 每帧由 `update_mgr` 调用，通常无需手动调用 |

属性：`timers`（`timer_id -> handle`）、`last_ms`、`escape_ms`。

#### 2.2.3 `Timer` 类（`script/feature/timer.lua`）

面向对象封装，通过 `quanta.make_timer()` 创建：

```lua
local timer_obj = quanta.make_timer()
```

| 方法 | 说明 |
| --- | --- |
| `once(period, cb, ...)` | 先取消已有定时器，再注册一次性定时器 |
| `loop(period, cb, ...)` | 先取消已有定时器，再注册循环定时器 |
| `register(interval, period, times, cb, ...)` | 通用注册 |
| `change_period(period)` | 修改周期 |
| `unregister()` | 取消定时器；`__release()` 会自动调用，对象回收时无需手动清理 |

属性：`timer_id`（当前定时器 ID，未注册时为 `nil`）。

---

## 3. 用法

### 3.1 一次性定时器

```lua
local timer_mgr = quanta.get("timer_mgr")

-- 500ms 后执行一次；回调第一个参数是实际流逝毫秒数
local id = timer_mgr:once(500, function(escape_ms, tag)
    log_info("timeout: {}, tag: {}", escape_ms, tag)
end, "login_timeout")
```

### 3.2 循环定时器

```lua
-- 每 5 秒执行一次心跳
local heartbeat_id = timer_mgr:loop(quanta.enum("PeriodTime", "SECOND_5_MS"), function(escape_ms)
    log_info("heartbeat, elapsed = {}", escape_ms)
end)

-- 不再需要时取消
timer_mgr:unregister(heartbeat_id)
```

### 3.3 限定次数与首次延迟

```lua
-- 1 秒后首次触发，之后每 200ms 触发一次，共 3 次
timer_mgr:register(1000, 200, 3, function(escape_ms, index)
    log_info("retry {}: elapsed {}", index, escape_ms)
end, 1)
```

### 3.4 使用 Timer 对象

对象方式适合“一个业务对象持有一个定时器”的场景，重复调用 `once` / `loop` 会自动取消上一个定时器：

```lua
local Timer = import("feature/timer.lua")

local session_timer = quanta.make_timer()
function session_timer:start()
    session_timer:loop(1000, function(escape_ms)
        self:check_alive()
    end)
end

function session_timer:stop()
    session_timer:unregister()
end
```

### 3.5 修改周期

```lua
local id = timer_mgr:loop(1000, function() log_info("tick") end)
timer_mgr:change_period(id, 200)   -- 从当前 tick 起，改为每 200ms 触发
```

> 注意：C 层 `change()` 仅接受 `times < 0` 的循环定时器。对一次性或有限次数定时器调用 `change_period()` 不会生效。

### 3.6 注意事项

1. **精度 20 ms**：周期小于 20 ms 会被拒绝；20 ms 整除后的 tick 数决定实际周期。
2. **回调首参是流逝时间**：注册时传入的自定义参数从第二个参数开始接收。
3. **回调在协程中执行**：可以使用 `thread_mgr:sleep`、RPC 等可 yield 的调用，但不要做长时间 CPU 密集计算。
4. **及时取消**：长生命周期对象应在销毁时调用 `unregister()`；使用 `Timer` 对象则会在 `__release()` 中自动释放。
5. **线程隔离**：`timer` 实例是 `thread_local`，跨线程注册 / 取消需使用对应线程自己的 `timer_mgr`。
6. **循环定时器慎用闭包捕获**：`args` 表由 `TimerMgr` 持有，回调内修改捕获变量请注意生命周期。
7. **测试参考**：`server/test/basic/timer_test.lua` 覆盖了时间函数、once / loop / register / change_period / unregister 的完整用例。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/ltimer/src/ltimer.cpp` | C++ 分层时间轮实现与 `timer` 库导出；核心数据结构 `timer_node` / `lua_timer` |
| `extend/ltimer/ltimer.lmak`、`ltimer.mak`、`ltimer.vcxproj` | 定时器模块构建配置（lmake / make / MSVC） |
| `extend/luakit/include/lua_time.h` | `now` / `now_ms` / `now_ns` / `now_cs` / `steady` / `steady_ms` / `sleep` 基础时间函数 |
| `core/quanta/src/dynmic.cpp` | 通过 `luaL_requiref(L, "ltimer", luaopen_ltimer, 1)` 注册库 |
| `script/kernel.lua` | `require("ltimer")`；`quanta.startup()` 初始化时间、`run_frame()` 主循环 |
| `script/kernel/update_mgr.lua` | `attach_frame(timer_mgr)`，每帧调用 `on_frame(clock_ms)` |
| `script/kernel/timer_mgr.lua` | Lua 定时器管理器：精度对齐、注册、取消、改周期、协程分发 |
| `script/kernel/thread_mgr.lua` | `fork()` 协程池，承载定时器回调 |
| `script/feature/timer.lua` | 面向对象 `Timer` 封装，`quanta.make_timer()` 的构造目标 |
| `script/basic/basic.lua` | `quanta.make_timer()` 工厂函数 |
| `script/constant.lua` | `PeriodTime` 周期常量（毫秒 / 秒 / 分钟），注册定时器时推荐使用 |
| `server/test/basic/timer_test.lua` | 定时器功能测试用例 |
| `server/worker/wtest.lua` | 子线程中使用 `timer_mgr:once` 的示例 |

**调用链速查**

```text
quanta.run()
  └─ script/kernel.lua: run_frame()
      ├─ timer.time()                       -- 取时钟
      └─ update_mgr.update()
          └─ timer_mgr.on_frame(clock_ms)   -- script/kernel/timer_mgr.lua
              └─ timer.update(ticks)        -- extend/ltimer/src/ltimer.cpp
                  └─ lua_timer::execute() / shift()
              └─ thread_mgr:fork(cb, ...)   -- 执行业务回调
```
