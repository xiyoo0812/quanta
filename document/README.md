# 引擎文档

按模块组织 Quanta 引擎的设计原理与 API 说明。每篇文档统一结构：**原理 → API（C / LUA）→ 用法 → 文件引用参考**。

## C 扩展库

`extend/` 下每个目录对应一个按需加载的 Lua 库，这里收录其设计原理与 API 说明。

| 序号 | 文档 | 内容 |
| --- | --- | --- |
| 01 | [定时器](extend/timer.md) | 分层时间轮原理、C / Lua API、用法示例、文件引用参考 |
| 02 | [JSON 编解码](extend/json.md) | yyjson 原理、类型映射、C / Lua API、jsoncodec 挂载、文件引用参考 |
| 03 | [文件系统](extend/stdfs.md) | std::filesystem 封装、返回约定、C / Lua API、目录遍历与日志清理、文件引用参考 |
| 04 | [Excel 表格](extend/xlsx.md) | miniz + pugixml 解包、单元格 / 日期解析、C / Lua API、配置表导出、文件引用参考 |
| 05 | [CSV 表格](extend/csv.md) | rapidcsv 原理、解码结构、编码规则、workbook 视图、C / Lua API、文件引用参考 |
| 06 | [XML 解析](extend/xml.md) | pugixml 树映射、`__attr` / `__text` 约定、C / Lua API、文件引用参考 |
| 07 | [TOML 配置](extend/toml.md) | toml11 类型映射、动态加载、C / Lua API、文件引用参考 |
| 08 | [LMDB 存储](extend/lmdb.md) | 事务 / quick / batch / cursor 四层 API、codec、枚举、高层封装、文件引用参考 |
| 09 | [SQLite 数据库](extend/sqlite.md) | exec / find / prepare 两条路径、返回码、BLOB 编解码、高层封装、文件引用参考 |
| 10 | [导航寻路](extend/detour.md) | navmesh 反序列化、坐标缩放、取点 / 寻路 / 贴地 API、返回形态、文件引用参考 |
| 11 | [压缩与 ZIP](extend/zip.md) | 六算法编解码、zipcodec、ZIP 内脚本加载、参数与返回约定、文件引用参考 |
| 12 | [加密与安全](extend/tls.md) | 哈希 / HMAC / PBKDF2 / Base64 / CRC / XXTEA、RSA、tlscodec 握手、文件引用参考 |
| 13 | [日志系统](extend/log.md) | 异步无锁队列、级别 / 标志、滚动文件、Lua 封装、文件引用参考 |
| 14 | [Protobuf 协议](extend/protobuf.md) | 描述符加载、pb / grpc codec、字段类型、枚举查询、文件引用参考 |
| 15 | [多线程 Worker](extend/worker.md) | 独立 Lua VM、RPC 路由、无锁队列、scheduler 封装、文件引用参考 |
| 16 | [性能分析](extend/profile.md) | Lua hook 采样、统计字段、火焰图 SVG、watch / ignore、文件引用参考 |
| 17 | [KCP 可靠 UDP](extend/kcp.md) | ikcp 封装、listen / accept、codec 衔接、帧驱动、文件引用参考 |
| 18 | [AOI 视野管理](extend/aoi.md) | 网格地图、视野半径、enter / leave 通知、热区、文件引用参考 |
| 19 | [数据库协议与 BSON](extend/luadb.md) | Redis / MySQL / PostgreSQL / MongoDB 协议 codec、BSON 文档与特殊类型、枚举、文件引用参考 |

> `luakit`、`luabus`、`luadb`、`ljson`、`ltimer`、`lstdfs`、`luatls` 等基础库由引擎在 C++ 层静态注册，其余按需 `require` 加载；C++ 对象方法用冒号调用。

## 核心组件

引擎底座（非 `extend/` 扩展库）：Lua 工具库、网络总线与程序入口。

| 序号 | 文档 | 内容 |
| --- | --- | --- |
| 01 | [Lua 工具库](core/luakit.md) | kit_state、codec_base、luabuf / slice、callable、GUID / 哈希 / Hex 工具、Lua 全局表与标准库扩展、文件引用参考 |
| 02 | [网络总线](core/luabus.md) | socket_mgr / socket_node、事件循环、HTTP / HTTP2 / gRPC / WS 协议 codec、proto / flag / relay / h2 常量、文件引用参考 |
| 03 | [程序入口](core/quanta.md) | 启动链、全局 quanta 表、主循环、signal / daemon、嵌入模式、文件引用参考 |

## 功能模块

脚本层提供的跨服务通用能力与对应运维约定。

| 序号 | 文档 | 内容 |
| --- | --- | --- |
| 01 | [可观测性](feature/observability.md) | 日志 / 指标 / 链路三支柱，模式与配置，服务发现，Alloy 运维与后端（Loki / Prometheus / Tempo / OpenObserve），查询与方案评估 |
