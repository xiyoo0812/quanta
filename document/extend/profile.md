# 性能分析（Profile）

`profile` 是 Quanta 引擎的 Lua 性能采样扩展库：通过 Lua hook 统计每个函数的调用次数、耗时（含挂起等待），输出文本统计表或**火焰图 SVG**。它支持按文件 / 函数监控与过滤、协程挂起识别，是定位热点的工具。库内部用 `LUA_MASKCALL | LUA_MASKRET` hook 采集调用栈，导出为全局表 `profile`（底层库名 `lprofile`）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/lprofile/src/lprofile.cpp` | 注册 `profile` 库、采样开关与输出函数 |
| C++ 采样层 | `extend/lprofile/src/lprofile.h` | hook 回调、调用树、`eval_data` 统计、火焰图 SVG 生成 |
| C++ 基础层 | `extend/luakit/include/lua_kit.h` | `lib_hooker` 钩子（库加载时记录 C 函数名） |
| Lua 封装层 | `script/basic/profile.lua` | `quanta.profile` / `perfwatch` / `perfignore` / `flamedump` / `perfdump` |
| Lua 测试 | `server/test/feature/profile_test.lua` | 采样、dump、火焰图生成用例 |

---

## 1. 原理

### 1.1 整体链路

`profile` 通过替换 `coroutine.create` 并给主协程挂 hook，捕获所有 CALL / RET 事件，维护每协程的调用栈与全局调用树。函数返回时结算耗时写入 `eval_data`（文本统计）与 `flame_node`（火焰图）。

```mermaid
flowchart LR
    A["profile.hook()"] --> B["替换 coroutine.create + lua_sethook(CALL|RET)"]
    B --> C["prof_hook(): 采集调用/返回事件"]
    C --> D{"事件"}
    D -->|CALL/TAILCALL| E["压栈 call_frame + flame_child() 建树"]
    D -->|RET| F["settle_frame(): 结算耗时"]
    F --> G["record_eval() → eval_data"]
    F --> H["flame_node: self/total/suspend time"]
    G --> I["profile.dump(top) → 统计表"]
    H --> J["profile.flame(path) → SVG 火焰图"]
```

关键设计点：

1. **按需启用**：`hook()` 安装 hook 与替换 `coroutine.create`，`enable()` / `disable()` 控制是否记录（`t_profilable`）。
2. **挂起识别**：`coroutine.yield` / `coroutine.resume` 被列入 `m_suspend_funcs`，其耗时记为 `suspend_time`，火焰图可区分墙钟（含挂起）与 CPU（不含挂起）两种口径。
3. **过滤 / 聚焦**：`ignore*` 系列排除系统库 / 函数 / 文件；`watch` 指定关注的文件或函数（关注文件非空时只记录这些文件）。
4. **一次性 dump**：`dump()` 内部 `m_evals.clear()`，一批数据只能 dump 一次。

### 1.2 统计字段

`dump(top)` 返回数组，每项字段：

| 字段 | 含义 | 单位 |
| --- | --- | --- |
| `name` / `src` / `line` / `flag` | 函数名 / 源文件 / 定义行 / `"L"`（Lua）或 `"C"` | — |
| `avg` | 平均耗时 | ms |
| `min` / `max` | 最小 / 最大耗时 | ms |
| `all` | 总耗时 | ms |
| `per` | 占总时间百分比 | % |
| `suspend` | 平均挂起耗时 | ms |
| `count` | 调用次数 | — |

数据按 `total_time` 降序排列，`top` 参数限制返回条数。

### 1.3 火焰图

`flame(path, include_suspend)` 生成带交互（缩放 / 悬停）的 SVG 火焰图：

- **宽度**：默认按 `total_time`（墙钟，含挂起）；`include_suspend = false` 时按 `cpu_total`（剔除挂起）——见 `script/basic/profile.lua` 的 `quanta.flamedump`。
- **颜色**：按函数名 hash 生成 RGB，并做相邻去撞色。
- **过滤**：`flame_filter()` 综合 `watch` / `ignore` 与 `suspend` 节点决定是否显示。
- **限制**：`flame_max_nodes = 50000`，最大 64 行；无效路径返回 `false`。

### 1.4 生命周期与启用条件

`script/basic/profile.lua` 用环境变量 `QUANTA_PROFILE` 控制：

- 有值时 `require("lprofile")` 并立即 `profile.hook()`。
- `quanta.profile()` 开启采样；`quanta.perfdump(top)` 先 disable 再 dump；`quanta.flamedump(path, include_suspend)` 输出 SVG。

> 测试通过 `pcall(require, "lprofile")` 加载，已加载时 `package.loaded` 直接复用，不会重复 hook。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/lprofile/src/lprofile.cpp
namespace lprofile {
    thread_local profile tprofile;
    int open_lprofile(lua_State* L);
}
extern "C" LUALIB_API int luaopen_lprofile(lua_State* L);
```

`open_lprofile()` 用 `kit_state(L, true)` 注册 `profile` 表，`add_library_hooker(&tprofile)` 挂接库加载钩子（记录 C 函数名），`register_lib("profile", ...)` 设为全局。需 `require("lprofile")` 加载。

#### 2.1.2 核心类

```cpp
// extend/lprofile/src/lprofile.h
class profile : public lib_hooker {
    void enable();                              // 开始采样
    void disable();                             // 停止采样
    int hook(lua_State* L);                     // 安装 hook（替换 coroutine.create）
    int watch(lua_State* L);                    // 关注文件/函数
    int dump(lua_State* L, int top);            // 输出统计表
    bool flame(cpchar filename, bool include_suspend);  // 输出火焰图
    int ignore(lua_State* L, cpchar library);   // 忽略库/函数
    void ignore_file(cpchar filename);
    void ignore_func(cpchar funcname);
};
```

| 方法 | 说明 |
| --- | --- |
| `on_lib_load` | 库加载时记录 C 函数指针 → 名字映射（如 `table.insert`） |
| `prof_hook` | CALL / RET 事件处理，维护调用栈与调用树 |
| `settle_frame` | 函数返回时结算 self / total / suspend 耗时 |
| `record_eval` | 按函数指针累计统计到 `m_evals` |

### 2.2 Lua 层 API

#### 2.2.1 `profile` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `profile.hook()` | 无 | 无 | 安装 hook（通常在启动阶段调用一次） |
| `profile.enable()` | 无 | 无 | 开始采样 |
| `profile.disable()` | 无 | 无 | 停止采样 |
| `profile.dump(top)` | 条数上限 | 统计数组 | 输出并清空统计（一次性） |
| `profile.flame(path, include_suspend)` | SVG 路径；是否含挂起（默认 true） | `boolean` | 生成火焰图 |
| `profile.watch(name, target)` | 源文件名；可选表与函数名 | 无 | 关注文件 / 函数 |
| `profile.ignore(library)` | 库名 / 函数名 | 无 | 忽略某库或函数（如 `"table"`） |
| `profile.ignore_file(filename)` | 源文件名 | 无 | 忽略某文件 |
| `profile.ignore_func(funcname)` | 函数名 | 无 | 忽略某函数 |

#### 2.2.2 `quanta` 封装（`script/basic/profile.lua`）

| 函数 | 说明 |
| --- | --- |
| `quanta.profile()` | 开启采样（`QUANTA_PROFILE` 生效时） |
| `quanta.perfwatch(source, target)` | 关注文件 / 函数 |
| `quanta.perfignore(source)` | 忽略文件 |
| `quanta.flamedump(filename, include_suspend)` | 输出火焰图；`false` 用 CPU 口径 |
| `quanta.perfdump(top)` | disable + dump + 打印统计表 |

---

## 3. 用法

### 3.1 采样与统计

```lua
-- QUANTA_PROFILE 已设置时，profile.hook() 已在 profile.lua 中执行
quanta.profile()                         -- 开始采样
-- ... 执行待分析的负载 ...
quanta.perfdump(20)                      -- 输出前 20 条统计（内部先 disable 再 dump）
```

统计表格式（name / avg / min / max / all / per / suspend / count / src:line）。

### 3.2 火焰图

```lua
quanta.flamedump("./profile.svg")          -- 墙钟口径（含协程挂起）
quanta.flamedump("./profile_cpu.svg", false)  -- CPU 口径（剔除挂起）
```

生成的 SVG 支持点击帧缩放、悬停查看详情、Reset Zoom。

### 3.3 关注与过滤

```lua
quanta.perfwatch("server/lobby/lobby.lua")       -- 只关注该文件
quanta.perfwatch("do_work", some_table)          -- 关注某表的函数
quanta.perfignore("server/net/handler.lua")      -- 忽略某文件
profile.ignore("table")                          -- 忽略整个 table 库
```

### 3.4 测试中的完整流程

`server/test/feature/profile_test.lua`：

```lua
local prof = load_prof()
prof.hook()
prof.watch("busy_work", _G)                -- 关注目标函数
prof.enable()
busy_work(100000)                          -- 负载
prof.disable()
local evals = prof.dump(20)                -- 统计（一次性）
prof.flame(svg_path, true)                 -- 火焰图
```

### 3.5 注意事项

1. **先 `require("lprofile")`**：C 库名是 `lprofile`，全局表名 `profile`；`script/basic/profile.lua` 用 `QUANTA_PROFILE` 控制加载。
2. **hook 只装一次**：`require` 已加载时复用 `package.loaded`，不会重复 hook；测试用 `pcall(require, ...)` 兼容。
3. **dump 是一次性的**：`dump()` 内部清空 `m_evals`，同一批数据只能 dump 一次；需多次分析要重新 enable 采样。
4. **火焰图两种口径**：`include_suspend=true`（默认）按墙钟含挂起；`false` 按 CPU 剔除挂起，适合分析纯计算热点。
5. **perfdump 会先 disable**：`quanta.perfdump` 内部已 disable，调用后需重新 `profile()` 才能继续采样。
6. **过滤优先级**：watch 的函数总是记录；watch 文件非空时只记录这些文件；系统库 / 函数默认忽略（io/os/math/table/string 等）。
7. **开销**：CALL|RET hook 有明显开销，仅用于分析，不要在生产长期开启。
8. **测试参考**：`server/test/feature/profile_test.lua` 覆盖采样、dump 字段与火焰图生成。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/lprofile/src/lprofile.cpp` | `profile` 库注册入口、采样开关与输出函数 |
| `extend/lprofile/src/lprofile.h` | hook 采集、调用树、`eval_data` 统计、火焰图 SVG 生成 |
| `extend/luakit/include/lua_kit.h` | `lib_hooker` 库加载钩子 |
| `extend/lprofile/lprofile.lmak`、`lprofile.mak`、`lprofile.vcxproj` | profile 模块构建配置 |
| `script/basic/profile.lua` | `quanta.profile` / `perfwatch` / `perfignore` / `flamedump` / `perfdump` 封装 |
| `server/test/feature/profile_test.lua` | 性能采样功能测试 |

**调用链速查**

```text
require("lprofile") → profile.hook()
  └─ 替换 coroutine.create + lua_sethook(CALL|RET)
  └─ prof_hook() → 调用栈 → settle_frame()
      ├─ record_eval() → m_evals → profile.dump() → 统计表
      └─ flame_node 调用树 → profile.flame() → SVG（墙钟/CPU 口径）

Lua 封装: quanta.profile() / perfdump() / flamedump() / perfwatch() / perfignore()
```
