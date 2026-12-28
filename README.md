# Quanta

> 一个基于 Lua 的轻量级分布式游戏服务器引擎框架。

Quanta 以 C++ 实现底层能力、以 Lua 承载游戏逻辑，主服务通过 `router` 组成星形拓扑，业务以服务为单位水平扩展。框架内置网络、协议、数据库、缓存、协程、热更新与机器人测试等能力，开箱即用。

## 目录

- [核心特性](#核心特性)
- [目录结构](#目录结构)
- [快速开始](#快速开始)
  - [环境要求](#环境要求)
  - [编译](#编译)
  - [工程生成（lmake）](#工程生成lmake)
  - [配置与运行](#配置与运行)
- [内置服务](#内置服务)
- [如何应用到项目](#如何应用到项目)
- [能力清单](#能力清单)
- [引擎文档](#引擎文档)
- [引擎架构](#引擎架构)
- [许可证](#许可证)

## 核心特性

- **轻量**：核心精简，模块以动态库按需加载。
- **易上手**：统一使用 Lua 编写业务逻辑，面向对象、协程、热更新均有现成封装。
- **稳定**：单线程帧驱动 + 分层时间轮，避免多线程共享状态。
- **易扩展**：C++ 扩展以独立 `extend/l*` 库形式提供，Lua 侧通过 `import` / `require` 组合。
- **热更新**：支持游戏逻辑与配置热更新，配合信号与 GM 框架使用。
- **分布式**：星型拓扑，router 统一路由，服务发现与监控内置。

## 目录结构

```text
quanta/
├── core/               # 引擎核心（C++）
│   ├── luabus/         # 网络底层（TCP/UDP/KCP/HTTP 等）
│   └── quanta/         # 主程序、动态库加载、应用生命周期
├── extend/             # C++ 扩展模块，每个目录对应一个 Lua 库
│   ├── ltimer/         # 定时器（timer）
│   ├── lua/            # Lua 运行时与 lualib
│   ├── luakit/         # C++ 公共工具（时间、ID、容器等）
│   └── ...             # ljson / luapb / luabus / lualog / lworker ...
├── script/             # Lua 内核与通用业务框架
│   ├── kernel/         # 帧驱动、定时器、事件、配置、路由等内核组件
│   ├── feature/        # Timer、Worker、Scheduler、Metric 等通用封装
│   ├── basic/          # 基础库封装（import、class、property 等）
│   └── network/        # 网络服务封装
├── server/             # 各服务入口与业务实现
│   ├── router/ gateway/ login/ lobby/ center/ ...
│   └── test/           # 内置测试用例
├── proto/              # protobuf 协议定义与生成工具
├── tools/              # lmake、Excel 导出、GM 控制台等辅助工具
├── bin/                # 运行目录（二进制、配置、日志）
│   ├── config/         # 配置模板 template/、环境实例 environ/、生成配置 *.conf
│   ├── develop/ release/ x-nix/  # 各平台编译产物
│   └── quanta.sh / quanta.bat / test.sh / test.bat / setup.sh / setup.bat
├── document/           # 引擎文档
├── Makefile            # unix 平台构建入口
└── all.sln             # Windows（MSVC）解决方案
```

## 快速开始

### 环境要求

| 平台 | 编译器要求 |
| --- | --- |
| Windows | Visual Studio 2022 及以上（C++20） |
| Linux | GCC 13 及以上（C++20） |
| macOS | Clang 15 及以上（C++20） |
| Android | Termux + Clang（C++20） |

主分支已升级到 **C++20**，请使用支持该标准的工具链。

### 编译

**Windows**

打开工程根目录的 `all.sln`（或仅核心工程的 `quanta.sln`），选择 `develop` / `release` 配置编译即可。

**Linux / macOS / Android**

在项目根目录执行：

```bash
make all      # 完整构建：Lua、扩展、核心与补充模块
make proj     # 仅构建 Lua、扩展与核心（跳过 backup 部分）
```

编译产物按环境分目录存放：Windows 为 `bin/develop`（develop）和 `bin/release`（release，开启 O2 优化）；Linux / macOS / Android 统一为 `bin/x-nix`。

### 工程生成（lmake）

项目使用 [lmake](https://github.com/xiyoo0812/lmake.git) 管理，工程文件已随仓库生成；仅当新增扩展时才需要重新生成。

根目录 `lmake` 配置：

```lua
--lmake
SOLUTION = "quanta"        -- 工程名
LMAKE_DIR = "tools/lmake"  -- lmake 目录
```

子项目通过各自的 `*.lmake` 描述，重新生成命令：

```bash
# linux / mac / android
./bin/lua ./tools/lmake/lmake.lua .
# windows
./bin/lua.exe ./tools/lmake/lmake.lua .
```

### 配置与运行

1. 在 `bin/config/environ/` 下参照 `quanta.conf` 生成一份环境配置实例。
2. 在 `bin/` 目录执行 `setup` 脚本：它会先把对应环境的二进制复制到 `bin/` 根目录，再根据模板生成 `bin/config/` 下的服务配置。

```bash
# linux / mac / android：默认从 bin/x-nix 复制，参数为配置实例名
./setup.sh quanta

# windows：依次输入环境名和配置实例名
setup.bat
#>> please input your env (develop/release): develop
#>> please input your conf name: quanta
```

3. 启动体验：

```bash
# linux / mac / android
./quanta.sh     # 启动完整服务集群
./test.sh       # 仅启动测试服务

# windows
quanta.bat
test.bat
```

## 内置服务

| 服务 | 说明 |
| --- | --- |
| `router` | 星形拓扑中心，提供路由服务 |
| `gateway` | 客户端接入网关 |
| `login` | 登录服务 |
| `lobby` | 大厅服务 |
| `center` | 中心服务：服务发现注册、GM 指令分发、HTTP 启停与监控 |
| `dbsvr` | 基础数据库访问服务 |
| `proxy` | 基础 HTTP 访问服务 |
| `cachesvr` | 数据缓存服务 |
| `accord` | 自动化测试：RobotEditor 用例编排 + Robot 模拟客户端，独立于集群运行 |
| `test` | 测试服务，提供基础测试能力 |

## 如何应用到项目

建议**引擎与业务代码分离**：业务仓库以子模块方式引入 `quanta`，服务入口、配置、协议、配置表放在业务仓库。可参考 Godot + Lua 客户端示例项目 [wxdt](https://gitee.com/xiyoo0812/wxdt)：

```text
my-game/
├── quanta/            # quanta 子模块（引擎：core/ extend/ script/ server/ bin/）
├── server/            # 业务服务入口与逻辑，与引擎 server/ 同名文件优先
│   ├── gateway.lua
│   ├── config/        # Excel 导出的业务配置
│   └── gateway/       # 业务网关实现
├── client/            # Godot 客户端工程
├── godot-lua/         # Godot Lua 运行时，C++ 源码由引擎同步过来
├── proto/             # 业务协议
├── deploy/            # Excel 配置表（xlsm）
├── sbin/              # 运行目录：二进制 + config/ + proto/ + logs/
├── quanta.bat         # 编译引擎并把产物拷贝到 sbin
└── godot.bat          # 同步引擎 C++ 源码到 godot-lua
```

接入步骤：

1. **引入引擎**：`git submodule add https://gitee.com/xiyoo0812/quanta quanta`，然后 `git submodule update --init --recursive`。
2. **编写服务入口**：在业务 `server/` 下创建同名入口文件（如 `gateway.lua`），`import("kernel.lua")` 后调用 `quanta.startup(...)`，在其中监听端口、加载业务模块；启动配置通过 `set_env("QUANTA_ENTRY", "gateway")` 指定入口。
3. **覆盖引擎实现**：在配置模板中用 `add_path("LUA_PATH", "!/../server/?.lua;")` 把业务 `server/` 放在引擎路径之前——同名服务由业务覆盖，未覆盖的服务继续使用引擎内置版本。
4. **编译**：Windows 执行 `quanta.bat`（在子模块内编译 `quanta.sln`，并把 `bin/develop` 下的 dll / exe 拷贝到 `sbin/`）；Linux / macOS 执行 `make all` 后用 `setup.sh` 复制二进制。
5. **生成配置**：在 `sbin/config/environ/` 维护环境实例（如 `wxdt.conf`），在 `sbin/config/template/` 维护模板，执行 `setup.bat` / `setup.sh` 生成 `sbin/config/*.conf`。
6. **启动集群**：逐服务启动，例如 `wxdt.bat` 依次拉起 center、router、cache、mongo、gateway、online、login、lobby；每个进程由配置文件与 `--index` / `--port` 区分。
7. **配置表与协议**：Excel 表放 `deploy/`，用 `quanta.exe --entry=excel2lua` 同时导出到服务端 `server/config/` 与客户端 `client/scripts/config/`；协议放 `proto/`，生成后供 `sbin/proto/` 引用。
8. **客户端同源能力**：`godot.bat` 把引擎的 `luakit`、`ltimer`、`luadb`、`luabus`、`lualog`、`luapb` 等 C++ 源码同步到 `godot-lua/quanta/`，使客户端与服务端共用同一套时间、编解码与协议实现。

## 能力清单

- **数据库**：mongo、redis、mysql、pgsql、sqlite、clickhouse
- **KV 存储**：redis、lmdb、etcd
- **网络协议**：TCP / UDP C/S、WebSocket C/S、HTTP / HTTP2 C/S、KCP、gRPC（C）
- **数据协议**：protobuf、json / xml / yaml / toml 配置、Excel（xlsx / xlsm / csv）导出
- **安全与编解码**：SSL、BASE64 / MD5 / RSA / SHA 系列 / HMAC、协议加密与压缩、脚本文件加密
- **基础能力**：文件系统、异步日志、协程调用、RPC、性能与流量统计、游戏数据缓存、面向对象机制
- **工程框架**：GM 功能框架、服务发现、行为树机器人测试、逻辑 / 配置热更新
- **自动化测试**：`accord` 服务内置 RobotEditor（HTTP 10401），可视化编排用例，以真实客户端身份连入集群做功能与压测

## 引擎文档

文档位于 [`document/`](document/README.md)，按模块组织。每篇文档统一结构：**原理 → API（C / LUA）→ 用法 → 文件引用参考**。

### C 扩展库

| 文档 | 内容 |
| --- | --- |
| [定时器](document/extend/timer.md) | 分层时间轮原理、C / Lua API、用法、文件引用参考 |
| [JSON 编解码](document/extend/json.md) | yyjson 编解码原理、类型映射、C / Lua API、jsoncodec 挂载、文件引用参考 |
| [文件系统](document/extend/stdfs.md) | std::filesystem 封装、返回约定、C / Lua API、目录遍历与日志清理、文件引用参考 |
| [Excel 表格](document/extend/xlsx.md) | miniz + pugixml 解包、单元格 / 日期解析、C / Lua API、配置表导出、文件引用参考 |
| [CSV 表格](document/extend/csv.md) | rapidcsv 原理、解码结构、编码规则、workbook 视图、C / Lua API、文件引用参考 |
| [XML 解析](document/extend/xml.md) | pugixml 树映射、`__attr` / `__text` 约定、C / Lua API、文件引用参考 |
| [TOML 配置](document/extend/toml.md) | toml11 类型映射、动态加载、C / Lua API、文件引用参考 |
| [LMDB 存储](document/extend/lmdb.md) | 事务 / quick / batch / cursor 四层 API、codec、枚举、高层封装、文件引用参考 |
| [SQLite 数据库](document/extend/sqlite.md) | exec / find / prepare 两条路径、返回码、BLOB 编解码、高层封装、文件引用参考 |
| [导航寻路](document/extend/detour.md) | navmesh 反序列化、坐标缩放、取点 / 寻路 / 贴地 API、返回形态、文件引用参考 |
| [压缩与 ZIP](document/extend/zip.md) | 六算法编解码、zipcodec、ZIP 内脚本加载、参数与返回约定、文件引用参考 |
| [加密与安全](document/extend/tls.md) | 哈希 / HMAC / PBKDF2 / Base64 / CRC / XXTEA、RSA、tlscodec 握手、文件引用参考 |
| [日志系统](document/extend/log.md) | 异步无锁队列、级别 / 标志、滚动文件、Lua 封装、文件引用参考 |
| [Protobuf 协议](document/extend/protobuf.md) | 描述符加载、pb / grpc codec、字段类型、枚举查询、文件引用参考 |
| [多线程 Worker](document/extend/worker.md) | 独立 Lua VM、RPC 路由、无锁队列、scheduler 封装、文件引用参考 |
| [性能分析](document/extend/profile.md) | Lua hook 采样、统计字段、火焰图 SVG、watch / ignore、文件引用参考 |
| [KCP 可靠 UDP](document/extend/kcp.md) | ikcp 封装、listen / accept、codec 衔接、帧驱动、文件引用参考 |
| [AOI 视野管理](document/extend/aoi.md) | 网格地图、视野半径、enter / leave 通知、热区、文件引用参考 |
| [数据库协议与 BSON](document/extend/luadb.md) | Redis / MySQL / PostgreSQL / MongoDB 协议 codec、BSON 文档与特殊类型、枚举、文件引用参考 |

> `luakit`、`luabus`、`luadb`、`ljson`、`ltimer`、`lstdfs`、`luatls` 等基础库由引擎静态注册，其余按需 `require` 加载；对象方法用冒号调用。

### 核心组件

| 文档 | 内容 |
| --- | --- |
| [Lua 工具库](document/core/luakit.md) | kit_state、codec_base、luabuf / slice、callable、GUID / 哈希 / Hex 工具、Lua 全局表与标准库扩展、文件引用参考 |
| [网络总线](document/core/luabus.md) | socket_mgr / socket_node、事件循环、HTTP / HTTP2 / gRPC / WS 协议 codec、proto / flag / relay / h2 常量、文件引用参考 |
| [程序入口](document/core/quanta.md) | 启动链、全局 quanta 表、主循环、signal / daemon、嵌入模式、文件引用参考 |

### 功能模块

| 文档 | 内容 |
| --- | --- |
| [可观测性](document/feature/observability.md) | 日志 / 指标 / 链路三支柱、模式与配置、服务发现、Alloy 运维与后端（Loki / Prometheus / Tempo / OpenObserve）、查询与方案评估 |

## 引擎架构

Quanta 采用分层设计：底层 C++ 负责性能敏感与系统调用，上层 Lua 负责业务组织；主循环由 C++ 驱动，Lua 侧以“帧”为单位更新各内核组件。

<img src="document/images/architecture-layers.png" alt="引擎分层架构" width="100%">

集群部署采用**星形结构**：`center` 兼任注册中心与控制面，**所有服务（router、gateway、login、lobby、cache、dbsvr、robot 等）都向 center 注册并保持心跳**；`router` 集群作为消息路由中心，承载服务间的业务通信；GM 指令与运维操作则由 `center` 沿注册连接直接下发，不占用 router；`gateway`、`login` 独立部署并与客户端直连；数据层对接 mongo / redis / etcd 等外部存储。

<img src="document/images/architecture-cluster.png" alt="集群部署拓扑" width="100%">

## 许可证

见 [LICENSE](LICENSE)。
