# 导航寻路（Detour）

`detour` 是 Quanta 引擎的导航网格寻路扩展库，为游戏 AI 提供随机取点、区域取点、路径查询、射线检测、贴地 / 地面点计算等能力。库内部绑定 **Recast Detour**（开源导航网格库）的 `dtNavMesh` / `dtNavMeshQuery`，把二进制 navmesh 数据还原成内存结构后以 Lua 对象暴露，导出为全局表 `detour`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/ldetour/src/ldetor.cpp` | 注册 `detour` 库、`nav_mesh` / `nav_query` 类 |
| C++ 封装层 | `extend/ldetour/src/detour.h`、`detour.cpp` | navmesh 反序列化、查询封装、坐标缩放、Lua 返回组装 |
| C++ 第三方库 | `extend/ldetour/src/detour/` | Recast Detour 本体（NavMesh / Query / Builder / Common 等） |
| Lua 测试 | `server/test/feature/detour_test.lua` | 加载 navmesh、创建 query、取点 / 寻路 / 贴地、性能测试 |

> 文件名 `ldetor.cpp` 是源码中的实际拼写（少了一个 `u`），不是笔误。

---

## 1. 原理

### 1.1 整体链路

Detour 的对象有两层：`nav_mesh`（导航网格，从二进制数据还原）与 `nav_query`（查询器，在 mesh 上执行寻路 / 取点）。一个 mesh 可创建多个 query，query 持有自己的滤波器和临时缓存。

```mermaid
flowchart LR
    A["读取 detour.bin"] --> B["detour.create_mesh(buf, size)"]
    B --> C["nav_mesh::create(): 校验 magic/version<br/>init + addTile 逐块加载"]
    C --> D["nav_mesh 对象"]
    D --> E["mesh.create_query(max_nodes, scale)"]
    E --> F["nav_query: init + 分配 polys/points 缓存"]
    F --> G["random_point / around_point / find_path /<br/>raycast / point_valid / find_valid_point / find_ground_point"]

    subgraph 坐标约定
        H["Lua 整数坐标"] -->|"÷ scale"| I["Detour 浮点坐标(cm)"]
        I -->|"× scale"| J["Lua 整数坐标返回"]
    end
```

关键设计点：

1. **二进制格式校验**：`nav_mesh::create()` 读取头部 `nav_set_header`（magic / version / num_tiles / params），magic 必须是 `'MSET'`，version 为 1，否则返回失败，`create_mesh` 返回 `nil`。
2. **两层对象**：`nav_mesh` 负责数据与 tile，`nav_query` 负责查询；查询器由 `mesh.create_query(max_nodes, scale)` 创建。
3. **坐标缩放**：Lua 侧用整数坐标，内部 Detour 用浮点（单位通常是厘米）；`scale` 是"米 → 厘米"的倍率（测试用 100），输入 `x / scale`，输出 `x * scale`（`pformat()` 取整）。
4. **查询滤波器**：`nav_query` 持有 `dtQueryFilter`，`raycast` 会显式设置 include/exclude flags，其余方法用默认 filter（继承默认 area cost）。

### 1.2 输入坐标与返回值形态

所有查询方法的坐标参数是 **整数**，按 `(x, y, z)` 传递；返回值形态不统一，需要区分：

| 方法 | 成功返回 | 失败返回 |
| --- | --- | --- |
| `random_point()` | `x, y, z`（3 个整数） | `false` |
| `around_point(x,y,z,radius)` | `x, y, z` | `false` |
| `find_ground_point(x,y,z,y_offset)` | `x, y, z` | `false` |
| `find_valid_point(sx,sy,sz,ex,ey,ez,along)` | `true, x, y, z` | `false` |
| `raycast(sx,sy,sz,ex,ey,ez)` | `true[, x, y, z]`（命中点） | `false` |
| `find_path(sx,sy,sz,ex,ey,ez)` | `path_count, path`（点数为整数，path 为扁平数组） | `0` |
| `point_valid(x,y,z)` | `boolean` | — |

> `raycast` 有两种成功形态：射线穿过整个区间（`t > 1`）时只返回 `true`；发生命中时返回 `true, hit_x, hit_y, hit_z`。`find_path` 的第一个返回值是**点数**，第二个是扁平坐标数组 `[x1,y1,z1, x2,y2,z2, ...]`，不是点对象数组。

### 1.3 `find_path` 的语义

`find_path` 用 `findNearestPoly` 定位起点 / 终点所在多边形，再 `findPath` + `findStraightPath` 生成平滑直线路径：

- 起点或终点找不到多边形时返回 `0`（不可达 / 坐标非法）。
- 若终点不在路径最后一个多边形上，用 `closestPointOnPoly` 把终点钳制到最近多边形（**部分路径**也返回，不保证到达终点）。
- 路径点数量计入 `path_count`，坐标经 `pformat()` 转回整数。

### 1.4 搜索范围与限制

| 参数 / 行为 | 值 | 说明 |
| --- | --- | --- |
| 默认 `half_extents` | `{2, 4, 2}` | `findNearestPoly` 的轴搜索半径（内部单位，米） |
| `around_point` 半径上限 | 40（内部单位） | 传入 radius 超过时钳制为 40；最多重试 3 次寻找合法随机点 |
| `find_ground_point` 的 y 搜索 | 最大 32（内部单位） | `y_offset / scale` 超过 32 时钳制 |
| `create_query` 的 `max_nodes` | 测试用 64 | 决定 `polys` / `points` 临时缓存大小，也限制寻路多边形与路径点上限 |

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/ldetour/src/ldetor.cpp
namespace ldetour {
    static nav_mesh* create_mesh(const char* buf, size_t sz);
    int open_ldetour(lua_State* L);
}
extern "C" LUALIB_API int luaopen_ldetour(lua_State* L);
```

- `create_mesh`：创建 `nav_mesh` 并 `create(buf, sz)`；失败删除对象并返回 `nullptr`（Lua 得到 `nil`）。
- `open_ldetour()`：注册 `nav_query`、`nav_mesh` 类与 `create_mesh` 函数；`register_lib("detour", ...)`。
- 需 `require("ldetour")` 动态加载。

#### 2.1.2 核心 C++ 类

```cpp
// extend/ldetour/src/detour.h
class nav_mesh {
    int create(const char* buf, size_t sz);          // 反序列化 + init + addTile
    int get_max_tiles();                             // nvmesh->getMaxTiles()
    nav_query* create_query(const int max_nodes, float scale);
};

class nav_query {
    int create(dtNavMesh* mesh, const int max_nodes, float scaled);
    int random_point(lua_State* L);
    int around_point(lua_State* L, int32_t x, int32_t y, int32_t z, int32_t radius);
    int find_path(lua_State* L, int32_t sx, int32_t sy, int32_t sz, int32_t ex, int32_t ey, int32_t ez);
    int raycast(lua_State* L, int32_t sx, int32_t sy, int32_t sz, int32_t ex, int32_t ey, int32_t ez);
    bool point_valid(lua_State* L, int32_t x, int32_t y, int32_t z);
    int find_valid_point(lua_State* L, ..., bool is_along_surface);
    int find_ground_point(lua_State* L, int32_t x, int32_t y, int32_t z, int32_t y_offset);
};
```

| 方法 | 关键实现 | 说明 |
| --- | --- | --- |
| `nav_mesh::create` | 校验 `MSET` magic / version=1，`dtAllocNavMesh` + `init` + 逐 tile `addTile` | 数据来自 Recast 导出的二进制 |
| `nav_mesh::create_query` | `dtAllocNavMeshQuery` + `init(mesh, max_nodes)` + 分配缓存 | 失败返回 `nullptr` |
| `nav_query::create` | 保存 `qscale = scale`，创建默认 `dtQueryFilter` | scale 决定坐标换算 |
| `pformat` | `(int32_t)(v * qscale)` | 输出坐标取整 |

### 2.2 Lua 层 API

#### 2.2.1 `detour` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `detour.create_mesh(buf, size)` | 二进制字符串、长度 | `nav_mesh` / `nil` | 加载导航网格；magic / version 不符返回 `nil` |

#### 2.2.2 `nav_mesh` 对象

| 方法 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `mesh.get_max_tiles()` | 无 | `number` | 网格最大 tile 数 |
| `mesh.create_query(max_nodes, scale)` | 缓存节点数；坐标倍率 | `nav_query` / `nil` | scale 通常 100（米→厘米） |

#### 2.2.3 `nav_query` 对象

| 方法 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `query.random_point()` | 无 | `x, y, z` / `false` | 网格上的随机可导航点 |
| `query.around_point(x, y, z, radius)` | 圆心 + 半径 | `x, y, z` / `false` | 半径内随机点，内部上限 40 |
| `query.point_valid(x, y, z)` | 坐标 | `boolean` | 点是否可导航 |
| `query.find_path(sx,sy,sz,ex,ey,ez)` | 起点 + 终点 | `count, path` / `0` | `path` 为扁平坐标数组；不可达返回 0 |
| `query.raycast(sx,sy,sz,ex,ey,ez)` | 起点 + 终点 | `true[, x, y, z]` / `false` | 射线检测，命中时给出交点 |
| `query.find_valid_point(sx,sy,sz,ex,ey,ez,along)` | 起点、目标点、是否贴地 | `true, x, y, z` / `false` | 最远可达点；`along=true` 用 nav path，false 用 raycast |
| `query.find_ground_point(x, y, z, y_offset)` | 坐标 + y 偏移 | `x, y, z` / `false` | 查找点所在地面，y 搜索上限 32 |

> 所有坐标参数是整数；方法内部按 `1/scale` 转浮点计算，返回前乘 `scale` 取整。

---

## 3. 用法

### 3.1 加载导航网格并创建查询器

```lua
local detour = require("ldetour")

local file = io.open("./data/detour.bin", "rb")
local content = file:read("*all")
file:close()

local mesh = detour.create_mesh(content, #content)
if not mesh then
    log_err("load navmesh failed")
    return
end
log_info("max tiles = {}", mesh.get_max_tiles())

local query = mesh.create_query(64, 100)   -- 64 节点缓存，scale=100（米→厘米）
```

### 3.2 随机取点与合法性判断

```lua
local x, y, z = query.random_point()
if x ~= false and query.point_valid(x, y, z) then
    log_info("random point: ({}, {}, {})", x, y, z)
end

-- 指定半径内的随机点（radius 单位与内部坐标一致，内部上限 40）
local rx, ry, rz = query.around_point(x, y, z, 3000)
```

### 3.3 寻路

```lua
local count, path = query.find_path(sx, sy, sz, ex, ey, ez)
if count > 0 then
    for i = 1, count do
        local px, py, pz = path[(i - 1) * 3 + 1], path[(i - 1) * 3 + 2], path[(i - 1) * 3 + 3]
        log_info("waypoint {}: ({}, {}, {})", i, px, py, pz)
    end
else
    log_warn("no path (count = {})", count)   -- 起点 / 终点不合法或不可达
end
```

> `path` 是**扁平数组**，每 3 个元素是一点；不可达返回 `0`（不是 `false`）。部分路径会返回最接近终点的结果。

### 3.4 射线检测与贴地

```lua
local hit, hx, hy, hz = query.raycast(sx, sy, sz, ex, ey, ez)
if hit then
    if hx then log_info("hit at ({}, {}, {})", hx, hy, hz)  -- 命中
    else log_info("ray passed through")                      -- t>1，无交点
    end
end

-- 最远可达点（贴地模式）
local ok, vx, vy, vz = query.find_valid_point(sx, sy, sz, ex, ey, ez, true)

-- 地面点（y 偏移 600，内部 y 搜索上限 32）
local gx, gy, gz = query.find_ground_point(x, y - 500, z, 600)
```

### 3.5 性能建议

`server/test/feature/detour_test.lua` 做了 1000 次 `random_point + point_valid + find_path` 的压测。实践建议：

- `max_nodes` 决定寻路缓存上限，路径复杂时适当增大。
- 一个 mesh 可复用多个 query，避免频繁 `create_mesh`。
- `find_path` 返回扁平数组，遍历时按 3 个一组解析，避免重复建表。

### 3.6 注意事项

1. **先 `require("ldetour")`**：C 库名是 `ldetour`，注册后全局表名是 `detour`（`register_lib("detour", ...)`）。
2. **坐标为整数 + scale**：Lua 传整数，内部按 `scale` 缩放；mesh 与 query 的 scale 需与导航数据单位一致（通常 100）。
3. **返回值形态不统一**：取点方法失败返回单个 `false`；`find_path` 返回 `count, path`，失败返回 `0`；`raycast` / `find_valid_point` 以 `true` / `false` 开头。用多返回值接收时注意区分。
4. **导航数据格式**：必须是 Recast 导出的 `MSET` 二进制（magic `MSET`、version 1），普通文件无法加载。
5. **`find_path` 可能是部分路径**：不可达时返回最接近终点的路径，业务需自行判断是否真正到达终点。
6. **半径与 y 搜索有上限**：`around_point` 半径内部上限 40，`find_ground_point` 的 y 偏移上限 32（内部单位）。
7. **对象生命周期**：`mesh` / `query` 由 Lua GC 管理，析构时释放 Detour 资源；避免循环持有。
8. **测试参考**：`server/test/feature/detour_test.lua` 覆盖加载、取点、寻路、贴地与性能压测（依赖 `./data/detour.bin` 数据文件）。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/ldetour/src/ldetor.cpp` | `detour` 库注册入口；`create_mesh` 与类绑定（注意文件名拼写） |
| `extend/ldetour/src/detour.h` | `nav_mesh` / `nav_query` 类声明、坐标结构与枚举定义 |
| `extend/ldetour/src/detour.cpp` | 反序列化、查询实现、坐标缩放与 Lua 返回值组装 |
| `extend/ldetour/src/detour/` | Recast Detour 第三方库（NavMesh / Query / Builder / Common 等） |
| `extend/ldetour/ldetour.lmak`、`ldetour.mak`、`ldetour.vcxproj` | detour 模块构建配置 |
| `server/test/feature/detour_test.lua` | 导航寻路功能与性能测试（依赖 `./data/detour.bin`） |

**调用链速查**

```text
require("ldetour")
  └─ detour.create_mesh(buf, size) → nav_mesh::create()
      ├─ 校验 MSET magic / version=1
      └─ dtNavMesh::init + addTile()

  mesh.create_query(max_nodes, scale) → nav_query::create()
      └─ dtNavMeshQuery::init + 分配 polys/points 缓存

  查询（坐标 ÷scale → Detour，结果 ×scale → Lua 整数）:
      random_point() / around_point() → findRandomPoint[AroundCircle]
      point_valid() → findNearestPoly
      find_path() → findNearestPoly + findPath + findStraightPath → count, 扁平数组
      raycast() → findNearestPoly + raycast → true[, hit]
      find_valid_point() → moveAlongSurface / raycast + getPolyHeight
      find_ground_point() → findNearestPoly → 地面坐标
```
