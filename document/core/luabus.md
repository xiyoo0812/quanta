# 网络总线（Luabus）

`luabus` 是 Quanta 引擎的网络底座：基于 **epoll / IOCP** 的异步 socket 管理器，负责 TCP / UDP 连接、监听、RPC 消息路由、服务发现映射、组播与转发，并提供 **HTTP / HTTP2 / gRPC / WebSocket 协议 codec 与 URL 编解码**。上层 TCP / KCP / HTTP / WebSocket 驱动与 router 星形拓扑都建立在它之上。它向 Lua 导出 `luabus` 全局表（`create_socket_mgr`、`httpccodec`、`url_encode`、`host` 等）与四组协议常量（`proto_type` / `proto_flag` / `relay_type` / `h2_frame_type`）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `core/luabus/src/luabus.cpp` | 注册 `luabus` 库、工厂函数、枚举与四个类，初始化 HPACK / 静态头表 |
| 协议 codec | `src/codec.h`、`http.h`、`http2.h`、`hpack.h`、`websocket.h`、`url.h` | HTTP/1.x、HTTP/2、gRPC、WebSocket 编解码与 URL 编解码 |
| Socket 管理 | `src/lua_socket_mgr.cpp/.h`、`socket_mgr.cpp/.h` | `lua_socket_mgr`：连接 / 监听 / 路由 / 广播 / 映射 / `wait()` |
| Socket 节点 | `src/lua_socket_node.cpp/.h` | `lua_socket_node`：单连接的 RPC 调用与转发 |
| 底层 socket | `src/socket_tcp.cpp/.h`、`socket_udp.cpp/.h`、`socket_listener.cpp/.h`、`socket_stream.cpp/.h` | TCP / UDP 封装、监听、数据流 |
| 辅助 | `src/socket_dns.h`、`socket_ping.h`、`socket_region.h`、`socket_helper.cpp/.h`、`socket_relay` | DNS、ping、IP 归属、端口派生、中转 |
| Lua 使用层 | `script/kernel.lua`、`script/driver/socket.lua`、`network/*.lua` | 创建 socket_mgr、挂载协议 codec、RPC 收发 |

---

## 1. 原理

### 1.1 整体链路

`luabus` 的核心是 `lua_socket_mgr`，它在 `wait()` 中驱动事件循环，处理连接、收发与分发。上层协议驱动通过 `create_socket_mgr` 创建管理器，用 `listen` / `connect` 建立连接，用 `lua_socket_node` 的 `call_*` / `forward_*` 做 RPC。

```mermaid
flowchart LR
    subgraph 管理器
        A["luabus.create_socket_mgr(max_fd)"] --> B["lua_socket_mgr"]
        B --> C["listen(ip,port) / connect(ip,port)"]
        B --> D["wait(clock_ms, timeout): 驱动事件循环"]
    end

    subgraph 连接
        E["lua_socket_node（每个连接）"] --> F["call_pb / call_text: RPC 调用"]
        E --> G["forward_self/hash/relay/target/master/broadcast"]
        E --> H["set_codec / set_nodelay / set_timeout"]
    end

    subgraph 路由与映射
        I["map_router / map_client / map_server / map_group"]
        J["broadcast / broadgroup / query_servers / check_service"]
    end

    subgraph 主循环接入
        K["script/kernel.lua: run_frame()"]
        K --> D
        D --> L["socket_mgr:wait(clock_ms, 10)"]
    end
```

关键设计点：

1. **单一 socket_mgr**：master 在 `kernel.lua:init_network()` 中创建一个 `socket_mgr`（上限 `QUANTA_MAX_CONN`，默认 64），全局挂到 `quanta.socket_mgr`。
2. **事件循环由 Lua 帧驱动**：`run_frame()` 每帧调用 `socket_mgr:wait(sclock_ms, 10)`，10ms 超时；随后 `update_mgr:update()`。网络与业务更新在同一循环内。
3. **节点抽象**：`lua_socket_node` 代表一条连接，带 `ip` / `token` / `node_id` 属性，RPC 通过 `call_pb` / `call_text` 与六种 `forward_*` 方法路由。
4. **协议常量驱动**：`proto_type` / `proto_flag` / `relay_type` 决定消息类型（PB / RPC / TEXT）、标志（REQ / RES / ZIP / CRYPT / UNREACH / BAD）与转发方式（SELF / GROUP / CLIENT / SERVICE / BROADCAST）；`h2_frame_type` 描述 HTTP/2 帧类型。

### 1.2 四组枚举

| 枚举表 | 值 | 用途 |
| --- | --- | --- |
| `luabus.proto_type` | `PB`、`RPC`、`TEXT` | 协议类型 |
| `luabus.proto_flag` | `RES`、`REQ`、`ZIP`、`CRYPT`、`UNREACH`、`BAD` | 消息标志（请求 / 响应 / 压缩 / 加密 / 不可达 / 错误） |
| `luabus.relay_type` | `SELF`、`GROUP`、`CLIENT`、`SERVICE`、`BROADCAST` | 转发 / 投递目标类型 |
| `luabus.h2_frame_type` | `DATA`、`HEADES`、`PING`、`SETTINGS`、`GOAWAY`、`PRIORITY`、`RST_STREAM`、`PUSH_PROMISE`、`CONTINUATION`、`WINDOW_UPDATE` | HTTP/2 帧类型（`heades` 为源码拼写） |

前三组常量在 `script/feature/message.lua`、`network/rpc_*.lua`、`network/tcp_*.lua`、`gate_session.lua` 等处广泛使用，例如 `FLAG_REQ = luabus.proto_flag.REQ`、`RELAY_CLIENT = luabus.relay_type.CLIENT`；`h2_frame_type` 由 `script/driver/socketh2.lua` 使用。

### 1.3 主要对象

| 类 | 用途 | 主要方法 |
| --- | --- | --- |
| `lua_socket_mgr` | 连接 / 路由 / 事件循环 | `wait`、`listen`、`connect`、`broadcast`、`map_*`、`query_servers` |
| `lua_socket_node` | 单连接 RPC 与转发 | `call_pb`、`call_text`、`forward_*`、`set_codec`、`close` |
| `socket_tcp` | 底层 TCP | `send`、`recv`、`listen`、`connect`、`accept`、`close`、`set_buff_size` |
| `socket_udp` | 底层 UDP | `send`、`recv`、`bind`、`close`、`add_group`、`set_buff_size` |
| `socket_region` | IP 归属查询 | `search` |

### 1.4 辅助能力

`luabus.cpp` 还导出：

| 函数 | 说明 |
| --- | --- |
| `host()` | 获取本机 IP（`gethostip`） |
| `dns(domain)` | 域名解析（`gethostbydomain`） |
| `ping(...)` | ping 探测 |
| `ipconfig()` | 网络配置 |
| `ip2region(dbpath)` | 创建 IP 归属查询对象（需 ip2region 数据文件） |
| `derive_port(port, mode)` | 端口派生（INDUCE / INCR 模式），用于多实例端口分配 |

### 1.5 网络协议 codec

`codec.h` 集中提供 HTTP / HTTP2 / gRPC / WebSocket 的 codec 工厂与内容 codec 挂载；底层实现位于 `http.h`、`http2.h`、`hpack.h`、`websocket.h`、`url.h`。数据库协议 codec（Redis / MySQL / PostgreSQL / MongoDB）见 `luadb`，GUID / 哈希 / Hex 通用工具见 `luakit`，`xor_byte` 见 `luatls`。

**codec 链**：各协议 codec 继承 `luakit::codec_base`，`encode(L, index, len)` 编码、`decode(L)` 解码、`load_packet()` 判帧（长度 / 0 未到齐 / -1 错误）。`set_codec()` 串联外层与内层，`set_content_codec()` 给 HTTP 系 codec 按 `content-type` 挂内容 codec、按 `content-encoding` 挂压缩 codec，socket 只与最外层交互。

```mermaid
flowchart LR
    A["socket:send(table)"] --> B["外层 codec（TLS/WebSocket）"]
    B --> C["协议 codec（HTTP/HTTP2/gRPC）"]
    C --> D["内容 codec（json/protobuf/zip）"]
    D --> E["字节流 → 网络"]
    F["网络字节流"] --> G["load_packet(): 判帧"]
    G --> H["协议 codec.decode(): 解帧"]
    H --> I["内容 codec.decode() → Lua table"]
```

| 工厂函数 | 协议 | 角色 | 底层类 |
| --- | --- | --- | --- |
| `luabus.httpccodec()` | HTTP/1.x | 客户端 | `httpccodec` |
| `luabus.httpdcodec()` | HTTP/1.x | 服务端 | `httpdcodec` |
| `luabus.http2ccodec()` | HTTP/2 | 客户端 | `http2codec<h2c_stream>` |
| `luabus.http2dcodec()` | HTTP/2 | 服务端 | `http2codec<h2d_stream>` |
| `luabus.grpcccodec()` | gRPC | 客户端 | `http2codec<grpcc_stream>` |
| `luabus.wsscodec(codec, mask)` | WebSocket | 客户端 / 服务端 | `wsscodec` |

关键设计点：

1. **线程级缓冲**：协议 codec 通过 `luabus::get_buff()` 取 `thread_local luabuf`（`lcbuf`），避免频繁分配。
2. **初始化**：`luaopen_luabus` 先调用 `init_huffman_tree()`（HTTP/2 HPACK）与 `init_static_headers(get_buff())`，再注册库；`kernel.lua` 的 `require("luabus")` 完成加载。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// core/luabus/src/luabus.cpp
namespace luabus {
    int open_luabus(lua_State* L);       // 注册类、枚举与工厂函数
}
extern "C" LUALIB_API int luaopen_luabus(lua_State* L);
```

`luaopen_luabus()` 先执行 `init_huffman_tree()` 与 `init_static_headers(get_buff())`，再由 `open_luabus()` 用 `kit_state(L, true)` 注册 `luabus` 表、四个类、四组枚举与协议 codec 工厂，`register_lib("luabus", ...)` 设为全局。`script/kernel.lua` 中 `require("luabus")` 加载。

#### 2.1.2 核心类

```cpp
// lua_socket_mgr.h（主要）
class lua_socket_mgr {
    void wait(uint64_t clock_ms, int timeout);
    bool listen(...);  bool connect(...);
    int broadcast(lua_State* L, codec_base* codec, uint32_t kind);
    void map_client(uint32_t client_id, int32_t token);
    void map_group(uint32_t group_id, uint32_t client_id, bool enter);
    void map_server(uint32_t client_id, uint32_t server_id, uint32_t token);
    int map_router(uint32_t node_id, int32_t token);
    std::vector<uint32_t> query_servers(uint32_t client_id);
    bool check_service(uint32_t server_id, uint32_t client_id);
};
```

### 2.2 Lua 层 API

#### 2.2.1 `luabus` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `luabus.create_socket_mgr(max_fd)` | 最大连接数 | `socket_mgr` | 创建 socket 管理器 |
| `luabus.tcp(noblock, reuse)` | 非阻塞；复用 | `socket_tcp` | 创建底层 TCP socket |
| `luabus.udp(noblock, broadcast, reuse)` | 标志 | `socket_udp` | 创建底层 UDP socket |
| `luabus.host()` | 无 | `string` | 本机 IP |
| `luabus.dns(domain)` | 域名 | `string` | 域名解析 |
| `luabus.ping(...)` | — | — | ping 探测 |
| `luabus.ipconfig()` | 无 | — | 网络配置 |
| `luabus.ip2region(dbpath)` | 数据文件路径 | `socket_region` | IP 归属查询对象 |
| `luabus.derive_port(port, mode)` | 端口；模式 | `number` | 端口派生 |
| `luabus.httpccodec()` / `httpdcodec()` | 无 | codec | HTTP/1.x 客户端 / 服务端 codec |
| `luabus.http2ccodec()` / `http2dcodec()` | 无 | codec | HTTP/2 客户端 / 服务端 codec |
| `luabus.grpcccodec()` | 无 | codec | gRPC 客户端 codec |
| `luabus.wsscodec(codec, mask)` | 下层 codec；是否掩码 | codec | WebSocket codec |
| `luabus.set_content_codec(base, type, content, encoding)` | HTTP codec；类型串；内容 codec；压缩 codec | 无 | 按 content-type / content-encoding 挂载子 codec |
| `luabus.url_encode(s)` / `url_decode(s)` | 字符串 | `string` | URL 编解码 |

#### 2.2.2 `lua_socket_mgr` 对象

| 方法 | 说明 |
| --- | --- |
| `wait(clock_ms, timeout)` | 驱动事件循环（每帧调用） |
| `listen(ip, port)` / `connect(ip, port)` | 监听 / 连接 |
| `broadcast(...)` | 广播消息 |
| `map_group(group_id, client_id, enter)` | 组映射（加入 / 离开） |
| `map_router(node_id, token)` / `map_client(client_id, token)` / `map_server(...)` | 路由 / 客户端 / 服务映射 |
| `broadgroup(...)` | 组播 |
| `query_servers(client_id)` | 查询服务列表 |
| `check_service(server_id, client_id)` | 检查服务 |
| `set_relay_service(id)` | 设置中转服务 |
| `get_sendbuf_size()` / `get_recvbuf_size()` | 缓冲大小 |

#### 2.2.3 `lua_socket_node` 对象

| 方法 / 属性 | 说明 |
| --- | --- |
| `node.ip` / `node.token` / `node.node_id` | 对端 IP / token / 节点 ID |
| `node:call_pb(...)` / `call_text(...)` | PB / 文本 RPC 调用 |
| `node:forward_self/hash/relay/target/master/broadcast(...)` | 六种转发方式 |
| `node:set_codec(codec)` | 设置编解码器 |
| `node:set_nodelay(on)` / `set_timeout(ms)` | TCP_NODELAY / 超时 |
| `node:get_route_count()` | 路由数量 |
| `node:close()` | 关闭连接 |

---

## 3. 用法

### 3.1 创建 socket_mgr 并接入主循环

`script/kernel.lua` 的做法：

```lua
require("luabus")

-- 初始化网络
local function init_network()
    local max_conn = environ.number("QUANTA_MAX_CONN", 64)
    socket_mgr = luabus.create_socket_mgr(max_conn)
    quanta.socket_mgr = socket_mgr
end

-- 每帧驱动
local function run_frame()
    local sclock_ms = timer.clock_ms()
    socket_mgr:wait(sclock_ms, 10)
    local now_ms, clock_ms = timer.time()
    update_mgr:update(now_ms, clock_ms, THREAD_MASTER)
end
quanta.run = function() qxpcall(run_frame, "quanta run err: {}") end
```

### 3.2 使用协议常量

```lua
-- script/feature/message.lua / network/rpc_client.lua
local FLAG_REQ = luabus.proto_flag.REQ
local FLAG_RES = luabus.proto_flag.RES
local PROTO_PB = luabus.proto_type.PB
local RELAY_CLIENT = luabus.relay_type.CLIENT
```

### 3.3 端口派生与地址工具

```lua
-- http_server / kcp_server / rpc_server 用 derive_port 做多实例端口
local port = luabus.derive_port(base_port, mode)

-- 本机 IP / DNS
local host_ip = luabus.host()
local ip = luabus.dns("example.com")
```

### 3.4 节点 RPC 与转发

`script/driver/socket.lua` 与 `network/*.lua` 封装：

```lua
--  Resp. 通过 node 调用 / 转发
node:set_codec(protobuf.pbcodec())
node:call_pb(session_id, flag, trace_id, span_id, "master", rpc, ...)
node:forward_target(target_id, ...)
node:forward_broadcast(...)
```

### 3.5 挂载 HTTP / WebSocket / gRPC codec

```lua
-- script/network/http_server.lua / http_client.lua / ws_*.lua / socketh2.lua
local httpdcodec    = luabus.httpdcodec
local content_codec = luabus.set_content_codec
local hdcodec = httpdcodec()
content_codec(hdcodec, "application/json", jsoncodec(), nil)
socket:set_codec(hdcodec)

-- WebSocket：wsscodec 包住下层 HTTP codec；客户端 mask=true，服务端 false
local wss = luabus.wsscodec(luabus.httpccodec(), true)

-- HTTP/2 + gRPC：由 script/driver/socketh2.lua 选择 codec
local h2codec = luabus.http2ccodec()
local grpccodec = luabus.grpcccodec()
local H2_FRAME = luabus.h2_frame_type
luabus.set_content_codec(h2codec, "application/grpc", grpccodec, nil)
```

### 3.6 注意事项

1. **`luabus` 由 kernel.lua 加载**：C 库名与全局表名都是 `luabus`（`register_lib("luabus", ...)`），业务无需再 `require`。
2. **必须每帧 `wait`**：`socket_mgr:wait(clock_ms, 10)` 驱动所有网络事件，遗漏会导致连接无响应；`kernel.lua` 已接入 `run_frame`。
3. **对象方法冒号调用**：`socket_mgr` / `lua_socket_node` 的方法是 `new_class` 共享函数绑定，从第 1 个实参取 self，用冒号（`node:call_pb(...)`）；属性（`node.token` 等）仍用点号。
4. **常量而非数字**：优先用 `luabus.proto_flag.*` / `relay_type.*` 等枚举，不要硬编码数值。
5. **单 socket_mgr 全局共享**：master 只创建一个，业务通过 `quanta.socket_mgr` 访问，不要重复创建。
6. **底层 socket vs 管理器**：`luabus.tcp` / `udp` 是底层 socket（KCP 等使用），一般业务用 `socket_mgr` 与 `lua_socket_node`。
7. **`ip2region` 需数据文件**：`create_region` 加载失败返回 `nil`，需确认 `dbpath` 存在。
8. **协议 codec 归属**：HTTP / HTTP2 / gRPC / WS codec 与 `url_encode/decode` 来自 `luabus`；DB codec 来自 `luadb`；GUID / hash / hex 来自 `luakit`；`xor_byte` 来自 `luatls`。
9. **测试参考**：网络相关用例见 `server/test/network/`（`tcp_test.lua`、`kcp_test.lua`、`http_test.lua` 等）。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `core/luabus/src/luabus.cpp` | `luabus` 库注册入口、工厂函数、四组枚举、协议 codec 工厂与四个类 |
| `core/luabus/src/codec.h`、`http.h`、`http2.h`、`hpack.h`、`websocket.h`、`url.h` | HTTP/1.x、HTTP/2 / HPACK、gRPC、WebSocket 协议 codec 与 URL 编解码 |
| `core/luabus/src/lua_socket_mgr.cpp/.h` | `lua_socket_mgr`：连接、路由、广播、映射、`wait()` |
| `core/luabus/src/lua_socket_node.cpp/.h` | `lua_socket_node`：RPC 调用与转发 |
| `core/luabus/src/socket_mgr.cpp/.h` | 底层 socket 管理器 |
| `core/luabus/src/socket_tcp.cpp/.h`、`socket_udp.cpp/.h`、`socket_listener.cpp/.h`、`socket_stream.cpp/.h` | TCP / UDP / 监听 / 数据流 |
| `core/luabus/src/socket_dns.h`、`socket_ping.h`、`socket_region.h`、`socket_helper.cpp/.h`、`socket_relay` | DNS、ping、IP 归属、辅助、中转 |
| `script/kernel.lua` | `require("luabus")`、`create_socket_mgr`、`run_frame` 每帧 `wait` |
| `script/driver/socket.lua` | socket 封装、codec 挂载、RPC |
| `script/feature/message.lua`、`network/rpc_*.lua`、`network/tcp_*.lua` | 协议常量、RPC 收发、转发 |
| `server/test/network/` | TCP / KCP / HTTP / WebSocket 网络测试 |

**调用链速查**

```text
require("luabus") → luabus 全局表

启动:
  luabus.create_socket_mgr(max_fd) → lua_socket_mgr → quanta.socket_mgr
  每帧: kernel.run_frame() → socket_mgr:wait(clock_ms, 10) → 事件/收发/分发

连接:
  socket_mgr:listen(ip,port) / connect(ip,port) → lua_socket_node
      └─ set_codec(protobuf.pbcodec())
      └─ call_pb / call_text / forward_* → 消息经 proto_flag/relay_type 路由

协议 codec:
  luabus.httpccodec/httpdcodec/http2ccodec/http2dcodec/grpcccodec/wsscodec
      └─ set_content_codec(base, type, content_codec, encoding_codec)
      └─ codec_base.load_packet() → 判帧 → encode/decode → 内容 codec → Lua table

常量: luabus.proto_type / proto_flag / relay_type / h2_frame_type
工具: host / dns / ping / ipconfig / ip2region / derive_port / url_encode / url_decode
```
