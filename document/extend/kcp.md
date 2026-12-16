# KCP 可靠 UDP（KCP）

`kcp` 是 Quanta 引擎的 KCP 网络扩展库：在 UDP 之上提供可靠、有序、低延迟的传输（基于 **kcp** 协议的 C 实现 ikcp），以 codec 形式衔接业务数据。它同时实现服务端监听 / accept 与客户端连接，由帧循环驱动 `update(clock_ms)`。网络层的 `kcp_server.lua` / `kcp_client.lua` 在其之上封装了 RPC。导出为全局表 `kcp`（底层库名 `luakcp`）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/luakcp/src/luakcp.cpp` | 注册 `kcp` 库、`kcp_socket` 类，封装 UDP socket 与 ikcp |
| C++ 第三方库 | `extend/luakcp/src/ikcp.h` | KCP 协议实现（ARQ、拥塞控制、FEC 等） |
| C++ 基础层 | `extend/luakit/include/lua_codec.h` | `codec_base`，`set_codec` 挂载业务编解码器 |
| Lua 封装层 | `script/network/kcp_server.lua`、`kcp_client.lua` | 会话管理、RPC 收发、帧驱动 |
| Lua 使用层 | `script/feature/message.lua` | 消息打包与分发 |
| Lua 测试 | `server/test/network/kcp_test.lua` | 心跳请求往返测试 |

---

## 1. 原理

### 1.1 整体链路

`kcp` 用 UDP socket 承载 ikcp（可靠 UDP 层）。每个 `kcp_socket` 持有独立的 UDP fd 与 `ikcpcb`，ikcp 的输出经回调 `kcp_callback` → `udp_send` 发出；收到 UDP 包后 `ikcp_input` 喂给 ikcp，`ikcp_recv` 取出可靠数据，再交给 codec 解码为业务调用。

```mermaid
flowchart LR
    subgraph 发送
        A["kcp_socket.send_kcp(table)"] --> B["codec.encode() → 业务数据"]
        B --> C["ikcp_send()"]
        C --> D["kcp_callback → udp_send() (sendto)"]
    end

    subgraph 接收
        E["udp_recv(): recvfrom"] --> F["ikcp_input()"]
        F --> G["ikcp_recv() → 可靠数据"]
        G --> H{"listener?"}
        H -->|是| I["on_accept(): 新建会话 + swap_kcp"]
        H -->|否| J["codec.decode() → on_call RPC"]
    end

    subgraph 驱动
        K["每帧 kcp.update(clock_ms)"] --> L["kmgr.update(): 遍历所有 kcp_socket"]
        L --> M["ikcp_update + udp_recv（≤100ms 时间片）"]
    end
```

关键设计点：

1. **全局管理器**：`thread_local kcp_mgr kmgr` 用 `unordered_map<token, kcp_socket*>` 管理所有连接，`new_token()` 分配唯一 token。
2. **监听与 accept**：listener 的 `kcp_socket` 带 `m_mgr`（`ikcp_mgr`），收到首个包时 `m_mgr->on_accept(ip, port)` 创建新 socket，`swap_kcp()` 把当前 ikcp 实例转交新会话（listener 继续监听），并回调 Lua 的 `on_accept`。
3. **可靠传输**：ikcp 负责 ARQ 重传与流控，业务只管 `send_kcp` / 每帧 `update`。
4. **codec 衔接**：`set_codec()` 挂载业务 codec（通常是 `protobuf.pbcodec()`），收发时自动编解码。

### 1.2 连接状态与超时

`link_status`：`LINK_INIT = 0`（初始）、`LINK_READY = 1`（就绪）、`LINK_CLOSED = 2`（已关闭）。

- `listen(ip, port)`：bind 到指定地址，成功置 READY。
- `connect(ip, port)`：bind 到 `INADDR_ANY:0`（随机端口），记录目标 ip / port，置 READY。
- `update(time)`：检查超时（`time - m_livetime > m_timeout` 时 `on_error("kcp timeout")`），然后 `ikcp_update` + `udp_recv`。
- `close()`：置 CLOSED 并清 token（析构时释放 ikcp、socket 与 Lua VM）。

### 1.3 数据收发与错误

- `send_kcp`：codec 编码后 `ikcp_send`，数据长度须 `<= USHRT_MAX`（否则不发送，返回 0）；成功返回字节数。
- `udp_recv`：非阻塞 `recvfrom`（`WSAEWOULDBLOCK` / `10054` 视为无数据）；单帧处理上限 100ms；记录 `m_livetime`。
- `kcp_recv`：`ikcp_recv` 返回 -1 表示 EAGAIN（无数据），其他负值触发 `on_error`。
- 错误通过 Lua 回调 `on_error(token, err)` 通知（如 `"kcp timeout"`、`"udp sendto failed!"`、`"kcp input failed!"`）。

### 1.4 conv 常量

`KCP_CONV = 10131025` 作为所有 ikcp 实例的会话号（conv）。同一 conv 在点对点通信中保持一致。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/luakcp/src/luakcp.cpp
namespace luakcp {
    thread_local kcp_mgr kmgr;
    int open_luakcp(lua_State* L);
}
extern "C" LUALIB_API int luaopen_luakcp(lua_State* L);
```

`open_luakcp()` 注册 `kcp_socket` 类与 `connect` / `listen` / `close` / `update` 函数，`kmgr.setup(L)` 绑定 Lua 状态，`register_lib("kcp", ...)` 设为全局。需 `require("luakcp")` 加载。

#### 2.1.2 核心类

```cpp
class kcp_socket {
    bool setup(lua_State* L, int token, ikcp_mgr* mgr = nullptr);
    bool listen(const char* ip, int port);
    bool connect(const char* ip, int port);
    bool update(uint64_t time);
    int send_kcp(lua_State* L);
    void set_codec(codec_base* codec);
    void set_timeout(uint32_t to);
    void close();
};
class kcp_mgr : public ikcp_mgr {
    int update(int32_t now);
    void close(uint32_t token);
    kcp_socket* listen(const char* ip, int port);
    kcp_socket* connect(const char* ip, int port);
};
```

### 2.2 Lua 层 API

#### 2.2.1 `kcp` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `kcp.listen(ip, port)` | IP；端口 | `kcp_socket` / `nil` | 创建监听 socket |
| `kcp.connect(ip, port)` | 目标 IP；端口 | `kcp_socket` / `nil` | 创建客户端连接 |
| `kcp.close(token)` | 连接 token | 无 | 关闭指定连接 |
| `kcp.update(clock_ms)` | 单调毫秒 | 无 | 帧驱动，处理所有连接 |

#### 2.2.2 `kcp_socket` 对象

挂在 Lua 对象上的方法由业务直接调用（对象方法用点号，视封装而定）：

| 属性 / 方法 | 说明 |
| --- | --- |
| `socket.ip` / `socket.port` / `socket.token` | 对端 IP / 端口 / 连接 token |
| `socket.close()` | 关闭连接 |
| `socket.send_kcp(...)` | 经 codec 编码后发送，返回字节数 |
| `socket.set_codec(codec)` | 设置业务 codec（如 `protobuf.pbcodec()`） |
| `socket.set_timeout(ms)` | 设置空闲超时 |

> 业务Lua 侧还需在 socket 对象上实现回调 `on_call`（收到数据）、`on_accept`（新连接）、`on_error`（错误），由 C++ 通过 `object_call` 调用。

---

## 3. 用法

### 3.1 服务端监听

`script/network/kcp_server.lua` 的模式：

```lua
local kcp_update = kcp.update
local protobuf_mgr = quanta.get("protobuf_mgr")

function KcpServer:__init()
    self.codec = protobuf.pbcodec()
    update_mgr:attach_frame(self)     -- 每帧驱动
end

function KcpServer:on_frame(clock_ms)
    kcp_update(clock_ms)              -- 处理所有 kcp 连接
end

function KcpServer:listen(ip, port)
    self.listener = kcp.listen(ip, port)
    self.listener.set_codec(self.codec)
    self.listener.on_accept = function(new_socket)
        new_socket.set_codec(self.codec)
        -- 注册会话
    end
end
```

### 3.2 客户端连接与 RPC

`script/network/kcp_client.lua` / `server/test/network/kcp_test.lua`：

```lua
local client = KcpClient("127.0.0.1", 28282)
client:connect()

-- 协程内串行调用
local ok, res = client:call("NID_HEARTBEAT_REQ", { serial = 1, time = quanta.now_ms })
```

### 3.3 心跳往返测试

`kcp_test.lua` 注册 `NID_HEARTBEAT_REQ` 处理（响应 `serial + 1`），服务端 listen、客户端 connect 后做 5 轮 `call` 校验往返一致：

```lua
protobuf_mgr:register(self, "NID_HEARTBEAT_REQ", "on_heartbeat_req")
function KcpTest:on_heartbeat_req(message, body, response, session)
    response.time = quanta.now_ms
    response.serial = body.serial + 1
end
```

### 3.4 注意事项

1. **必须每帧 `kcp.update`**：否则收不到数据、重传不生效；`kcp_server` / `kcp_client` 已用 `update_mgr:attach_frame` 接入。
2. **先 `require("luakcp")`**：C 库名 `luakcp`，全局表名 `kcp`。
3. **codec 决定载荷格式**：默认无 codec 时无法发送；业务通常用 `protobuf.pbcodec()`，与 TCP 服务一致。
4. **单包上限 65535**：`send_kcp` 数据须 `<= USHRT_MAX`，大包需业务分包。
5. **超时需 `set_timeout`**：不设时无空闲超时；超时触发 `on_error("kcp timeout")`。
6. **回调用对象方法**：`on_call` / `on_accept` / `on_error` 是 C++ 通过 `object_call` 调用的对象方法，需在 Lua socket 对象上定义。
7. **token 标识连接**：`kcp.close(token)` 按 token 关闭；token 由 `new_token()` 分配，非零唯一。
8. **测试参考**：`server/test/network/kcp_test.lua` 覆盖 listen / connect / 心跳往返。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/luakcp/src/luakcp.cpp` | `kcp` 库注册入口、`kcp_socket` / `kcp_mgr`、UDP 收发与 ikcp 衔接 |
| `extend/luakcp/src/ikcp.h` | KCP 协议第三方实现 |
| `extend/luakit/include/lua_codec.h` | `codec_base` 抽象，供 `set_codec` 挂载 |
| `script/network/kcp_server.lua`、`kcp_client.lua` | KCP 服务端 / 客户端 Lua 封装（会话、RPC、帧驱动） |
| `script/feature/message.lua` | 消息打包与分发 |
| `server/test/network/kcp_test.lua` | KCP 心跳往返测试 |

**调用链速查**

```text
require("luakcp")
  └─ kcp.listen(ip,port) / kcp.connect(ip,port) → kcp_mgr → kcp_socket::setup()
      └─ ikcp_create + set_no_block(UDP fd)

发送: socket.send_kcp(...) → codec.encode() → ikcp_send → kcp_callback → udp_send(sendto)
接收: 每帧 kcp.update() → ikcp_update + udp_recv(recvfrom)
      └─ ikcp_input → ikcp_recv → codec.decode() → on_call / on_accept / on_error
```
