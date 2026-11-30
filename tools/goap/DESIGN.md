# GOAP 编辑器设计（第一版，已实现）

## 1. 目标与形态

给 `script/goap` 的纯 Lua GOAP 实现配一个可视化编辑器：能编辑世界事实、动作、目标，能调用真实 planner 求解并把计划/世界变化可视化，能导出运行时可直接加载的配置。

- **单文件 Web 应用**：`editor.html`，原生 HTML/CSS/JS + SVG，零第三方依赖，双击即可用 `file://` 打开。
- **深色主题**：VSCode 风格（#1e1e1e / #252526 / #0e639c），与 `tools/robot/editor.html` 视觉一致。
- **求解走 Lua 服务**：前端不做 JS 复刻，保证编辑器看到的计划与线上 `goap.Planner` 完全一致。
- **后端复用 accord**：`server/robot/accord/accord_mgr.lua` 新增 `/goap/*` 接口，并开启 CORS 以支持离线页面跨域求解。
- **脚本钩子用注册表 id**：配置里只存字符串 id，函数留在 Lua 侧，避免序列化与注入问题。

## 2. 目录与文件

```
tools/goap/
├── DESIGN.md          # 本设计
└── editor.html        # 单页编辑器（Web + SVG，零依赖）
```

用例只存在服务端 `./data/goaps/`，编辑器不读本地文件：启动拉清单 → 预载全部正文 → 打开第一个；服务端没有用例时停在空白工程，编辑后点「保存」才落盘。

编辑器现在是「一个用例 = 一份工程」：事实字典 + 场景 + 目标 + 动作集合。四类条目都允许多个，统一放在左栏抽屉里新建与挑选：

- **动作 / 事实**：全部画在画布上（动作按 3 列网格排在中间，事实在右侧单列往下叠）。
- **场景 / 目标**：抽屉里可以有多个，画布上只画当前选中的那一个；用工具栏的「场景」「目标」下拉切换（`state.scene` / `state.goal`），导出的 `default_scene` 就是当前场景，当前场景的 `goal` 字段跟随当前目标。

引擎侧：

```
script/goap/goap.lua                 # 单例管理器（load / run / create_agent / summary）
script/goap/planner.lua              # 新增 last_expanded 统计
server/robot/accord/accord_mgr.lua   # /robot/*、/goap/* 两级接口
server/test/feature/goap_test.lua    # 87 项断言，使用管理器接口调度
server/test.lua                      # 注册 goap 用例
```

存档目录（运行目录为 `bin/`，随服务自动创建）：

| 目录 | 内容 |
| --- | --- |
| `./data/cases/` | robot 编辑器用例（原 `./cases/`，已迁移） |
| `./data/goaps/` | goap 编辑器工程，与用例完全隔离 |

## 3. Lua 单例管理器

`goap.lua` 改为 `singleton()`，注册为 `quanta.goap_mgr`，同时保留 `_G.goap` 与全部工厂方法（`new_world` / `new_action` / `new_goal` / `new_planner` / `new_agent`）和类型导出，旧调用方式不变。

| 接口 | 说明 |
| --- | --- |
| `load(config)` | 加载编辑器导出配置，接收 table 或 JSON 字符串（后者需全局 `json.decode`）；返回 `true, diagnostics` 或 `false, err` |
| `run(goal, opts)` | goal 为目标名或临时 desired 表；opts 支持 `scene` / `world` / `budget`；返回计划、消耗、模拟轨迹、诊断 |
| `create_agent(opts)` | 用已加载的 actions 与场景 world 构建 `Agent`，自动挂上场景默认目标与预算 |
| `make_world(scene, overrides)` | 按场景构造世界，可用 overrides 临时覆盖事实 |
| `register_script(id, func)` | 注册脚本钩子，配置中的 `hooks` 按 id 解析 |
| `summary()` | 返回已加载配置的摘要（事实/动作/目标/场景/脚本/告警） |

`load` 的解码规则：

- 条件值 `number` = **数量下限**，bool/string = 精确相等；`"$del"` 转成 `goap.DEL` 哨兵。
- `consume` = 预算类消耗（按 repeat 累计、超 budget 剪枝）；`input` = 物品投入（进反向需求链）；`produce` = 数量产出；`effects` = 精确赋值。
- `hooks` 支持 action 的 `can_run/on_start/on_update/on_stop/_check` 与 goal 的 `on_achieved/on_failed`；未注册的 id 只产生告警，不阻断加载。
- 预算优先级：`run(opts).budget` > `scene.budget` > `goal.budget`。
- 静态校验产生告警：未声明事实、数字型 effects、数字需求无 produce 动作。

`run` 返回结构：

```json
{
  "ok": true,
  "goal": "kill_monster",
  "scene": "rich",
  "budget": { "gold": 30, "days_left": 5 },
  "desired": { "monster_dead": true },
  "world_before": { "gold": 30, "days_left": 5 },
  "plan": [{ "name": "buy_knife", "repeat_count": 1, "cost": 1,
             "preconditions": {}, "effects": { "has_knife": true },
             "produce": {}, "input": {}, "consume": { "gold": 20 } }],
  "spent": { "gold": 20 },
  "trace": [{ "step": 1, "name": "buy_knife", "repeat_count": 1, "world_after": {} }],
  "world_after": { "gold": 10, "days_left": 5, "monster_dead": true },
  "expanded": 3,
  "max_expand": 500,
  "diagnostics": [],
  "error": null
}
```

无解时 `ok=false`、`error="no plan found"`、`hints` 给出可能原因（无动作产出该事实、预算耗尽、搜索触顶 max_expand 等）。

## 4. 编辑器导出格式

一份工程 = 一个用例 JSON，存在 accord 的 `./data/goaps/`，由编辑器「保存」写入，可直接交给 `goap_mgr:load`。

```json
{
  "schema": 1,
  "name": "craft",
  "group": "example",
  "facts": {
    "gold":      { "type": "number", "init": 30, "desc": "金币" },
    "has_knife": { "type": "bool",   "init": false, "desc": "持有小刀" }
  },
  "actions": [
    { "name": "buy_knife", "cost": 1,
      "preconditions": {}, "effects": { "has_knife": true },
      "produce": {}, "input": {}, "consume": { "gold": 20 },
      "hooks": { "can_run": "" } }
  ],
  "goals": [
    { "name": "kill_monster", "priority": 10, "enabled": true,
      "desired": { "monster_dead": true }, "budget": {}, "min_runtime": 0,
      "hooks": { "on_achieved": "" } }
  ],
  "scenes": [
    { "name": "rich", "world": { "gold": 30, "days_left": 5 },
      "goal": "kill_monster", "budget": { "gold": 30, "days_left": 5 } }
  ],
  "default_scene": "rich",
  "planner": { "max_expand": 500 },
  "layout": { "action:buy_knife": { "x": 250, "y": 40 } },
  "view": { "minX": -320, "minY": -320, "w": 1200, "h": 760 }
}
```

编码约定：

- `group` 只用于编辑器分组与打开弹窗过滤；Lua 侧忽略。
- `scenes` / `goals` 都可以有多个：抽屉里维护全部条目，画布只渲染 `state.scene` / `state.goal` 指向的那个；`default_scene` 导出为当前场景。
- `type` 只用于编辑器输入控件与静态校验；运行时语义由值本身决定。
- **键值表的 key 一律从事实字典下拉选择，类型随事实自动带出**，避免手写名字/类型出错；`effects` 额外提供 `DEL` 选项。
- `DEL` 在键值表里用字符串 `"$del"`。
- `effects` 里的数字值会被告警（planner 反向应用遇到数字需求会剪枝，数量必须用 `produce`）。
- `budget` 的 Lua 函数形式不可序列化，编辑器只表达数值上限。
- `layout` 以 `类型:名称` 为键存节点坐标（`scene:` / `goal:` / `action:` / `fact:`），仅编辑器使用，Lua 侧忽略。
- `view` 是画布框（`minX` / `minY` / `w` / `h`，world 坐标），同样仅编辑器使用、Lua 侧忽略。保存时写入当前画布框，打开时以它为准、只在节点越界时向外扩。不存的话每次打开都会按节点坐标重新算框，整组平移（Ctrl+A + 方向键）会被新框原样抵消，存档再打开就像"回到原位"。

## 5. 界面

- **顶栏**：用例分组下拉 + 新增分组、用例名称、打开/保存/新建/刷新/删除（与 robot 编辑器同一套服务器存取逻辑）、**场景下拉 + 目标下拉**（决定画布上显示、求解时使用的那一个）、求解、缩放，最右侧一个跳转链接在新页面打开 robot 编辑器（不显示「已连接」状态，拉取失败只在日志与 toast 里体现）。服务地址写死 `http://127.0.0.1:10401`（与 `bin/goap.bat`、`bin/robot.bat` 一致），通过 `/goap` 打开时同源，不提供配置框。
- **左栏**：四个可折叠抽屉「动作 Action」「事实字典」「目标」「场景」，标题显示数量并带 `＋`；列表项只高亮主选（Ctrl+A 全选时左栏不跟着整列高亮，全选只体现在画布描边上；画布中的场景/目标标「画布中」），每行右侧有 `×` 可直接删除该条目（等价于选中后按 Delete），新增后自动展开对应抽屉并滚到可见位置。展开的抽屉平分左栏剩余高度（`flex:1 1 0`，与条目数量无关，新增节点不会改变高度），条目多了在抽屉内滚动；收起某个抽屉时其余抽屉补上它的空间。**新建场景/目标只进列表、不换画布**，要显示它得用顶栏下拉或属性面板的「切到画布上显示」。没有节点库面板，所有新增都从抽屉的 `＋` 进。**场景抽屉的 `＋` 是克隆**：以当前画布上的场景为模板，复制其 `world` / `budget` / `goal` 生成为 `原场景名_copy`（重名递增 `_copy2`、`_copy3`），副本与原场景是两份独立对象，改副本的世界初值不影响原场景；没有场景时才落一个空场景。
- **中部 SVG 画布**：场景 → 目标/事实初值、事实 → 动作（前置/投入/预算）、动作 → 目标（满足期望）四类连线；节点可自由拖拽到负坐标，SVG 尺寸随内容扩张，容器出现横竖滚动条，不再有左侧隐形边界；Ctrl+滚轮缩放（以视口中心为不动点，缩到比视口还小再放大能回到原位）、点选编辑、Delete 删除；**Ctrl+A 全选画布节点**（当前场景 + 当前目标 + 全部动作 + 全部事实），选中集存 `state.selIds`，主选 `state.selected` 描边更粗、属性面板编辑的是它；**方向键平移全部选中节点**（10px，Shift 1px 微调；平移时画布尺寸与滚动位置一律冻结，滚动条不动，和 robot 一致，位移在 viewBox 边界内夹住，要大范围挪动就用拖拽）。**选中/取消选中（Ctrl+A、Esc、点空白、点节点、改属性）都不重算画布**，否则重新按节点坐标算出的 viewBox 会把刚挪过的节点连同画布一起平移，看起来像弹回原位；只有新增/删除节点、拖拽松手、切换场景/目标、开关用例时才重算。打开用例时沿用它自己存档的 `view`，所以保存时的画面与重新打开后一致（整组平移也能留住）。Esc 从多选收回主选，焦点在输入框/下拉里时这些键归控件；求解后命中路径高亮、其余节点淡出。
- **滚动条**：画布 / 属性 / 结果 / 弹窗 / 顶栏统一一套——8px 细条、轨道透明、悬停才显形（`#4a4a4e`）；左栏抽屉与左栏本身常显滚动条（不用悬停，`#4a4a4e`，悬停变 `#5a5a5e`），都替代浏览器默认的白色滚动条。
- **右栏属性**：动作页含 name/cost、五张键值表（key 下拉、类型自动）、脚本钩子 id；目标页含 priority/enabled/min_runtime/desired；场景页含 name、world 初值、budget 上限；事实页含 key/type/init/desc。
- **底部结果**：计划步骤（动作 × repeat、cost、消耗）、世界变化（每步 diff）、诊断统计（expanded/max_expand、无解原因、配置告警）、日志（四个子面板共用 tab 栏右侧一个「清空」按钮，常显，一键清空计划 / 世界变化 / 诊断 / 日志，不切 tab、不动工程内容）。

## 6. accord 接口

两个编辑器各占一个命名空间，URL 层级一致：`/robot/*` 与 `/goap/*`，页面入口只有 `/robot` 与 `/goap`。集合用复数 `cases`，单个资源用单数 `case`。

handler 命名规则：`on_<模块>_<资源>` 读、`do_<模块>_<动作>` 写/操作、`del_<模块>_<资源>` 删、`run_<模块>_<动作>` 执行，模块与 URL 前缀一一对应（`on_robot_cases` ↔ `/robot/cases`）。

**robot**

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/robot` | robot 编辑器页面（唯一入口） |
| GET | `/robot/cases` | 用例文件名列表 `["名称", ...]`，不含正文 |
| GET | `/robot/case?name=x` | 单个用例原文 |
| POST | `/robot/case?name=x` | 保存用例（body 为用例 JSON） |
| DELETE | `/robot/case?name=x` | 删除用例 |
| POST | `/robot/run?open_id=` | 执行用例（原 `POST /case`，改名避免与存档资源冲突） |
| POST | `/robot/node?open_id=` | 执行单个节点 |
| POST | `/robot/stop?open_id=` | 停止执行 |
| GET | `/robot/status`、`/robot/message`、`/robot/logs` | 执行状态 / 消息 / 日志轮询 |
| GET | `/robot/protos` | 协议定义 |

**goap**

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/goap` | goap 编辑器页面（唯一入口） |
| GET | `/goap/cases` | 用例文件名列表 `["名称", ...]`，不含正文 |
| GET | `/goap/case?name=x` | **加载**单个工程，`msg` 为 JSON 原文（清单未命中时兜底） |
| POST | `/goap/case?name=x` | **保存**单个工程（body 为导出的 JSON 原文），只回 `success` |
| DELETE | `/goap/case?name=x` | 删除单个工程 |
| GET | `/goap/scripts` | 脚本钩子注册表 id 列表与加载状态 |
| GET | `/goap/summary` | 当前已加载配置摘要 |
| POST | `/goap/load` | 只加载配置到管理器，返回摘要 |
| POST | `/goap/plan` | **求解**：body `{ config, goal, opts }`，返回 `{ code, msg, data }`，data 即 `run()` 结果 |

清单只回名称，正文由前端在拿到列表后**全量预载**（并发上限 6，`GET /goap/case?name=`），分组标签与分组筛选因此对全部用例生效，而不是只对打开过的生效。服务端只负责文件读写，不做任何内容解析。`name` 会在服务端校验（拒绝空名、路径分隔符和 `..`），避免写到目录外。robot 侧（`/robot/cases` + `/robot/case`）同形态：启动时先拉列表再并发拉全部正文，子 CASE 执行参数、分组下拉随预载就位。

刷新语义：顶栏「刷新」= 强制重拉列表 + 全部正文（`refreshCases(false, true)`）；「打开」只静默同步列表，已有正文缓存不重复请求。

编解码全部交给 httpsvr（`content_codec` 注册的 jsoncodec），accord 侧不做任何 JSON 处理：

- `Content-Type: application/json` → body 已是 table，响应 table 自动转 JSON。用于 `/goap/plan`、`/goap/load`。
- `Content-Type: text/plain` → body 保持字符串，直接落盘。用于 `POST /goap/case`（工程原文）。
- 服务端不解析工程内容：`/goap/cases` 只回名称数组，`GET /goap/case` 的 `msg` 是工程原文，由前端 `JSON.parse` 后取 `group` 等字段。

`/goap/plan` 每次按请求里的 config 重新 `load`，再调用 `run`，因此编辑器里未保存的改动也能直接求解。所有响应带 CORS 头，`file://` 打开的编辑器固定请求 `http://127.0.0.1:10401`（与 `bin/goap.bat`、`bin/robot.bat` 一致），通过 `/goap` 打开时同源。

## 7. 使用方式

1. 启动 quanta 的 accord 服务（`bin/robot.bat` / `bin/goap.bat`，默认 `127.0.0.1:10401`）。
2. 浏览器打开 `http://127.0.0.1:10401/goap`；robot 编辑器在 `http://127.0.0.1:10401/robot`，两个顶栏最右侧互相有跳转链接（新页面打开）。也可直接双击 `tools/goap/editor.html`（此时接口固定走 `127.0.0.1:10401`）。
3. 启动时先拉 `/goap/cases` 名称列表、再并发预载全部正文，但**不自动打开任何用例**，停在空白工程（只有一个默认场景，不会载入本地示例）；点「打开」按分组挑选后开始编辑，点「保存」写入 `./data/goaps/<名称>.json`。
4. 左栏四个抽屉里点 `＋` 新建、点条目选中，右栏编辑；点和目标期望值都从事实字典下拉，不需要手写 key 与类型。动作/事实新建后直接上画布；场景的 `＋` 克隆当前场景（新世界从旧世界改起，比空场景好用），目标的 `＋` 建空目标；场景/目标新建后**只进列表**，用顶栏两个下拉切换画布上显示哪个（也可以选中条目后点属性面板的「切到画布上显示」）。
5. 点「求解」：Lua planner 返回计划并在底部展示。仓库里自带的 craft 用例（`data/goaps/craft.json`，rich，30 金/5 天）→ `buy_knife → kill_monster`，花 20 金；把场景 world 改成 9 金/9 天再求解，会走 `mine_iron_ore ×4 → refine_iron ×3 → gather_wood → craft_knife → kill_monster` 的生产链。
6. 画布快捷键：`Ctrl+A` 全选、方向键平移选中节点（10px，Shift 1px 微调，滚动条不动）、`Esc` 从多选收回主选、`Delete` 删除主选、`Ctrl+滚轮` 缩放。robot 编辑器同一套（`Ctrl+A` / 方向键 / Delete）。
7. 需要给程序运行时用时，Lua 侧直接 `goap_mgr:load(存档文本)`。

## 8. 测试与验证

`server/test/feature/goap_test.lua` 按编辑器导出格式构造三份工程配置（craft、hooks、agent_edges），通过 `goap_mgr:load` / `run` / `create_agent` 调度，共 **87 项断言全部通过**，覆盖：配置加载与摘要、三条求解路径、repeat_count 与预算消耗、模拟轨迹、无解诊断、参数覆盖、脚本钩子绑定、DEL 编解码、静态校验告警、目标优先级、世界变化触发重规划、失败重试。

另做过跨语言联调：把编辑器当前工程导出为 JSON → `json.decode` → `goap_mgr:load(string)` → `run`，得到 `buy_knife → kill_monster`、`spent.gold=20`，与 Lua table 配置一致；单场景/单目标数组结构可直接被管理器消费。

## 9. 已知约束

- 编辑器不再支持本地用例文件：用例只能存在服务端 `./data/goaps/`，`file://` 打开时接口固定走 `127.0.0.1:10401`，服务没起来就无法存取。
- `effects` 是精确赋值，不能满足数字需求；数量产出必须用 `produce`（编辑器会告警）。
- planner 的「至少一条贡献需求必须真正减少」检查会剪枝「DEL 目标 + 同名事实前件」的组合，配置里应避免。
- `budget` 的 Lua 函数形式、goal 的 `on_achieved/on_failed` 函数体不能进 JSON，只能通过脚本 id 注册。
- `run` 的 `trace` 是纯数据模拟，不触发脚本钩子；真实执行请用 `create_agent`。
- 抽屉列表的 `×` 只删条目本身，不清理其它条目对它的引用（例如动作的前置事实）；求解时这类悬空引用只会在诊断里报「fact 未声明」，不会崩。
- 用例正文在启动/刷新时全量预载：用例数量很多（数百个）时首屏会多花一轮并发请求（每次 6 个），换来分组与筛选的即时可用；单个用例拉取失败只标记 `loadFailed`，不影响其他用例。
