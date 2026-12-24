# AOI 视野管理（AOI）

`aoi` 是 Quanta 引擎的视野管理（Area of Interest）扩展库，用于游戏场景中高效地计算"谁进入 / 离开谁的视野"。它把地图切成二维网格，对象按格子归属，移动时只检查相邻格子的增量变化，通过 `on_enter` / `on_leave` 回调通知进出事件，避免全量距离计算。导出为全局表 `aoi`（底层库名 `laoi`）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/laoi/src/laoi.cpp` | 注册 `aoi` 库、`aoi` / `aoi_obj` 类与 `aoi_type` 枚举 |
| C++ 核心层 | `extend/laoi/src/aoi.h` | 网格地图、视野半径计算、enter / leave 通知、热区 |
| C++ 基础层 | `extend/luakit/include/lua_kit.h` | `kit_state::object_call` 调用 Lua 回调 |

---

## 1. 原理

### 1.1 整体链路

AOI 把地图按 `grid` 边长切成 `xgrid_num × zgrid_num` 个格子，每个对象登记到所在格。对象移动时，只比较新旧位置周围的格子集合，算出"进入视野"和"离开视野"的增量，再以成对 ID 的形式回调 Lua。

```mermaid
flowchart LR
    A["aoi.create_aoi(w,h,grid,radius,...)"] --> B["网格地图 m_grids[z][x]"]
    C["aoi.create_object(id, type)"] --> D["aoi_obj{eid, type, grid_x, grid_z}"]
    D --> E["aoi:attach(obj, x, z)"]
    E --> F["落入格子 + 计算周围 WATCHER → on_enter"]
    G["aoi:move(obj, x, z)"] --> H["get_around_objects(): 新旧格子差集"]
    H --> I["on_leave（离开）+ on_enter（进入）"]
    J["aoi:detach(obj)"] --> K["移除 + on_leave"]
```

关键设计点：

1. **网格化**：`convert_x(z)` 把世界坐标（可带偏移）转成格子索引；`m_aoi_radius` 是视野半径（以格子为单位）。
2. **观察者 / 被观察者**：`WATCHER`（观察者）与 `MARKER`（被观察者）两种类型。通知只在 WATCHER 与其他对象之间成对产生：`(watcher.eid, other.eid)`。
3. **增量计算**：`get_around_objects()` 根据移动方向只取新位置进入边、旧位置离开边的矩形区域，避免全图扫描。
4. **回调通知**：C++ 通过 `object_call(this, "on_enter" / "on_leave", eid_pairs)` 调用挂在 aoi 对象上的 Lua 方法，参数是扁平的 `{watcher_id, other_id, ...}` 数组。

### 1.2 通知规则

`attach` / `detach` / `move` 中构造 enter / leave 对的逻辑一致：

- 遍历相关格子中的每个 `cobj`（跳过自身）：
  - 若 `cobj` 是 WATCHER：产生 `(cobj.eid, obj.eid)` —— 对方观察新对象。
  - 若 `obj` 是 WATCHER：产生 `(obj.eid, cobj.eid)` —— 新对象观察对方。
- 两个条件都成立时（两个 WATCHER）会各产生一对。
- `on_leave` 先于 `on_enter` 调用（move 场景），便于业务先删后加。

### 1.3 热区

`add_hotarea(id, ghl, x, z)`：用热区格子边长 `ghl` 计算格子索引，把 `(nxgrid << 16 | nzgrid)` 映射到热区 ID。`move()` 的返回值是移动后位置的热区 ID（未命中返回 0），可用于场景分区切换等业务。

### 1.4 动态格子与对象类型

`create_aoi(w, h, grid, aoi_len, offset, dynamic)` 参数：

| 参数 | 含义 |
| --- | --- |
| `w` / `h` | 地图宽 / 高 |
| `grid` | 格子边长 |
| `aoi_len` | 视野半径（格数） |
| `offset` | 是否把坐标原点移到地图中心（`m_offset_w/h = w/2, h/2`） |
| `dynamic` | 动态格子：格子集合按需分配（`nullptr` 起步），空格子回收到 `grid_pools` |

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/laoi/src/laoi.cpp
namespace laoi {
    static aoi_obj* create_object(uint64_t id, uint8_t typ);
    static aoi* create_aoi(uint32_t w, uint32_t h, uint16_t grid,
                           uint16_t aoi_len, bool offset, bool dynamic);
    int open_laoi(lua_State* L);
}
extern "C" LUALIB_API int luaopen_laoi(lua_State* L);
```

`open_laoi()` 注册 `aoi` / `aoi_obj` 类与 `aoi_type` 枚举，`register_lib("aoi", ...)` 设为全局。需 `require("laoi")` 加载。

#### 2.1.2 核心类

```cpp
// extend/laoi/src/aoi.h
enum class aoi_type : uint16_t { WATCHER = 0, MARKER = 1 };
struct aoi_obj { uint64_t eid; aoi_type type; uint16_t grid_x, grid_z; };
class aoi {
    bool attach(lua_State* L, aoi_obj* obj, int32_t x, int32_t z);
    bool detach(lua_State* L, aoi_obj* obj);
    uint32_t move(lua_State* L, aoi_obj* obj, int32_t x, int32_t z);
    void add_hotarea(uint16_t id, uint16_t ghl, int32_t x, int32_t z);
};
```

### 2.2 Lua 层 API

#### 2.2.1 `aoi` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `aoi.create_aoi(w, h, grid, aoi_len, offset, dynamic)` | 地图宽高、格边长、视野半径、居中标志、动态标志 | `aoi` 对象 | 创建 AOI 场景 |
| `aoi.create_object(id, type)` | 对象 ID；`aoi_type` | `aoi_obj` 对象 | 创建对象（type 为枚举值） |
| `aoi.aoi_type.watcher` / `.marker` | — | 枚举值 | WATCHER / MARKER |

#### 2.2.2 `aoi` 对象

| 方法 / 属性 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `scene:attach(obj, x, z)` | 对象；世界坐标 | `boolean` | 加入场景并发 `on_enter` |
| `scene:detach(obj)` | 对象 | `boolean` | 移除并发 `on_leave` |
| `scene:move(obj, x, z)` | 对象；新坐标 | `uint32` | 移动，返回热区 ID；同格返回 0，越界返回 `0xFFFFFFFF`（-1） |
| `scene:add_hotarea(id, ghl, x, z)` | 热区 ID；格边长；坐标 | 无 | 注册热区 |
| `scene.on_enter` / `scene.on_leave` | Lua 回调，接收成对 ID 数组 | — | 由 C++ `object_call` 调用 |

#### 2.2.3 `aoi_obj` 对象

| 属性 | 说明 |
| --- | --- |
| `obj.x` / `obj.z` | 对象当前所在格子索引（`grid_x` / `grid_z`） |

---

## 3. 用法

### 3.1 创建场景与对象

```lua
local aoi = require("laoi")

-- 1000x1000 地图，格边长 10，视野半径 3 格，坐标居中，静态格子
local scene = aoi.create_aoi(1000, 1000, 10, 3, true, false)

-- 回调：参数是扁平的 {watcher_id, other_id, ...}
function scene.on_enter(pairs)
    for i = 1, #pairs, 2 do
        local watcher, other = pairs[i], pairs[i + 1]
        -- 通知 watcher：other 进入视野
    end
end
function scene.on_leave(pairs)
    for i = 1, #pairs, 2 do
        local watcher, other = pairs[i], pairs[i + 1]
        -- 通知 watcher：other 离开视野
    end
end
```

### 3.2 加入、移动与移除

```lua
local player = aoi.create_object(player_id, aoi.aoi_type.watcher)
local npc = aoi.create_object(npc_id, aoi.aoi_type.marker)

scene:attach(player, 100, 200)          -- 加入，可能触发 on_enter
scene:attach(npc, 105, 200)

local hot_id = scene:move(player, 130, 200)   -- 移动，返回热区 ID（无热区为 0）
if hot_id == 0xffffffff then
    -- 越界
end

scene:detach(player)                    -- 移除，可能触发 on_leave
```

### 3.3 热区

```lua
-- 以 50 为单位划分热区，坐标 (0,0) 处注册为热区 1
scene:add_hotarea(1, 50, 0, 0)
local zone = scene:move(player, 130, 200)   -- 返回所在热区 ID
```

### 3.4 注意事项

1. **先 `require("laoi")`**：C 库名 `laoi`，全局表名 `aoi`。
2. **回调挂在 aoi 对象上**：`on_enter` / `on_leave` 是 C++ `object_call` 调用的对象方法，必须定义在 `scene` 对象上（不是 `aoi` 库表）。
3. **参数是扁平成对数组**：`{watcher1, other1, watcher2, other2, ...}`，按 2 个一组解析。
4. **视野单位是格子**：`aoi_len` 是格数不是世界距离；实际视野距离 = `aoi_len * grid`。
5. **坐标偏移**：`offset=true` 时世界坐标先加 `w/2` / `h/2` 再除格边长，适合以地图中心为原点的坐标系。
6. **越界返回值**：`move` / `attach` 越界时，`move` 返回 `0xFFFFFFFF`（Lua 中表现为大数），`attach` 返回 `false`。
7. **动态格子**：`dynamic=true` 时空格子不预分配，适合大地图；内部用 `thread_local grid_pools` 复用格子集合。
8. **无内置测试 / 业务用例**：本项目 `server/test` 与 `script` 中未发现 laoi 的调用，使用时需自行验证回调语义。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/laoi/src/laoi.cpp` | `aoi` 库注册入口、`create_aoi` / `create_object`、`aoi_type` 枚举 |
| `extend/laoi/src/aoi.h` | 网格地图、视野计算、`attach` / `detach` / `move`、热区、回调 |
| `extend/laoi/laoi.lmak`、`laoi.mak`、`laoi.vcxproj` | aoi 模块构建配置 |
| `extend/luakit/include/lua_kit.h` | `kit_state::object_call`，用于触发 Lua 回调 |

**调用链速查**

```text
require("laoi")
  └─ aoi.create_aoi(...) → 网格地图 m_grids[z][x]
  └─ aoi.create_object(id, type) → aoi_obj

  scene:attach(obj,x,z) → convert_x/z → 落入格子 → 周围 WATCHER → on_enter(pairs)
  scene:move(obj,x,z)   → get_around_objects(新旧格差集)
      └─ on_leave(pairs) → on_enter(pairs) → 返回热区 ID
  scene:detach(obj)     → 移除 → on_leave(pairs)
```
