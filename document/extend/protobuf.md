# Protobuf 协议（Protobuf）

`protobuf` 是 Quanta 引擎的 Protocol Buffers 扩展库：加载 `.pb` 描述文件（`FileDescriptorSet`）后，用消息全名即可在 Lua table 与 protobuf 二进制之间转换，并提供带自定义包头（`pbcodec`）和 gRPC 帧头（`grpccodec`）的两种 codec。网络层（TCP / KCP / gRPC）、RPC 管理和 Prometheus / Zipkin 数据上报都依赖它。库内部是自己实现的轻量 protobuf 编解码器（不依赖 libprotobuf），导出为全局表 `protobuf`（底层库名 `luapb`）。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/luapb/src/luapb.cpp` | 注册 `protobuf` 库、`pb` / `grpc` codec、加载与查询函数 |
| C++ 编解码层 | `extend/luapb/src/luapb.h` | descriptor 解析、varint / wire type、字段编解码、map / repeated / oneof |
| C++ 基础层 | `extend/luakit/include/lua_codec.h` | `codec_base`，`pbcodec` / `grpccodec` 继承它 |
| Lua 管理层 | `script/kernel/protobuf_mgr.lua` | 加载描述符、注册消息 / 枚举、cmd 绑定、编解码调度 |
| Lua 使用层 | `script/network/{tcp,kcp,grpc}_*.lua`、`driver/{etcd,prometheus}.lua` | 网络 codec、gRPC、数据上报 |
| Lua 测试 | `server/test/feature/protobuf_test.lua` | 编解码往返、枚举、极值、默认值 |

---

## 1. 原理

### 1.1 整体链路

protobuf 使用前须加载描述符（`FileDescriptorSet`），它定义了消息、字段、枚举、service。`load` / `loadfile` 把描述符解析进线程级 `descriptor`，之后 `encode` / `decode` 按消息全名查找定义并转换。

```mermaid
flowchart LR
    subgraph 加载描述符
        A["protobuf.loadfile(pb 文件)"] --> B["read_file_descriptor_set()"]
        A2["protobuf.load(bytes)"] --> B
        B --> C["descriptor: messages / enums / services"]
        C --> D["field.location(): 绑定 metatable / 引用"]
    end

    subgraph 独立编解码
        E["protobuf.encode(name, table)"] --> F["find_message(name)"]
        F --> G["encode_message(): 按字段 wire type 编码"]
        G --> H["varint / I32 / I64 / LEN → Lua string"]
        I["protobuf.decode(name, bytes)"] --> J["decode_message(): 读 tag → 找字段 → 填充 table"]
    end

    subgraph 网络 codec
        K["pbcodec: 自定义 pb_header"] --> L["session/cmd/flag/type/target + 消息体"]
        M["grpccodec: grpc_header"] --> N["1字节压缩标志 + 4字节长度(网络序)"]
    end
```

关键设计点：

1. **线程级 descriptor**：`descriptor`、`pb_cmd_ids` / `pb_cmd_names` / `pb_cmd_indexs`、编解码缓冲 `lpbuf` 都是 `thread_local`。
2. **按全名定位消息**：`find_message("package.MsgName")` 从 descriptor 查找；`bind_cmd(cmd_id, name, fullname)` 建立 cmd ID / 短名到消息的映射，供网络 codec 使用。
3. **自实现 protobuf wire 格式**：支持全部标量 wire type（VARINT / I64 / LEN / I32）、嵌套 message、packed repeated、map、oneof、默认值与 proto3 语法。
4. **两种 codec**：`pbcodec` 用自定义 `pb_header`（含 session_id / cmd_id / flag / type / target_id / crc8 / len）；`grpccodec` 用标准 gRPC 帧头。

### 1.2 pb_header 与 grpc_header

`pbcodec` 的自定义包头（`#pragma pack(1)`，12 字节）：

```text
union { uint32_t length; struct { uint32_t type:4; uint32_t flag:5; uint32_t len:23; }; }
uint32_t target_id;   // 目标服务/实体 ID
uint16_t cmd_id;      // 协议 ID
uint16_t session_id;  // 会话 ID
uint8_t  crc8;        // 校验（字段存在，当前编码未计算）
```

- `len` 占 23 bit（上限 8M）；`load_packet()` 校验 `len >= sizeof(header)`，不足返回 -1，数据未到齐返回 0。
- `encode` 参数顺序：`session_id, cmd(数字或名), flag, type, target_id, table`。
- `decode` 依次压入：`包长, session_id, target_id, cmd_id, flag` + 消息字段。

`grpccodec` 的帧头：`uint8_t compose`（是否压缩）+ `uint32_t length`（网络字节序，上限 4G），`load_packet()` 用 `byteswap` 转换长度。

### 1.3 字段类型与映射

支持的 `field_type`（proto 标量）：double、float、int64、uint64、int32、fixed64、fixed32、bool、string、group、message、bytes、uint32、enum、sfixed32、sfixed64、sint32、sint64。对应 wire type 见源码 `new_pbfield()`。

编解码细节：

- **varint**：`read_varint` / `write_varint` 实现变长整数；`int32` / `int64` 负数按 64 位无符号 varint 编码；`sint32/64` 用 ZigZag（`encode_sint` / `decode_sint`）。
- **默认值**：`encode_default` 选项控制是否编码默认值；`decode` 时未出现的字段填默认值，或设置带 `__index` 默认值的 metatable（`use_mteatable` 选项，加载后可随时切换）。
- **map / repeated / oneof**：map 用 `decode_map` / `encode_map` 转成 Lua 表；repeated 解码兼容 packed / unpacked，编码元素与 map 的 key/value 不裁剪默认值；oneof 成员按字段名存于表中，未激活成员为 nil。

### 1.4 枚举与查询

- `protobuf.enum(fullname, key)`：key 是字符串时返回 ID，是数字时返回枚举名（双向）。
- `protobuf.messages()` / `enums()` / `services()` / `fields(name)`：反射查询。`protobuf_mgr.lua` 在加载后遍历这些接口，建立消息名 / 枚举名的 Lua 侧映射。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/luapb/src/luapb.cpp
namespace luapb {
    int open_luapb(lua_State* L);
}
extern "C" LUALIB_API int luaopen_luapb(lua_State* L);
```

`open_luapb()` 注册全部函数与 `pbcodec` / `grpccodec` 工厂；`register_lib("protobuf", ...)` 设为全局。`script/kernel.lua` 中 `require("luapb")` 加载。

#### 2.1.2 核心类

```cpp
class pbcodec : public codec_base {     // 自定义 pb 包头
    int load_packet() override;
    uint8_t* encode(lua_State* L, int index, size_t* len) override;
    size_t decode(lua_State* L) override;
};
class grpccodec : public codec_base {   // 标准 gRPC 帧头
    int load_packet() override;
    uint8_t* encode(lua_State* L, int index, size_t* len) override;
    size_t decode(lua_State* L) override;
};
struct pb_header { /* 见 §1.2 */ };
struct grpc_header { uint8_t compose; uint32_t length; };
```

### 2.2 Lua 层 API

#### 2.2.1 `protobuf` 库

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `protobuf.load(bytes)` | FileDescriptorSet 二进制串 | `true` | 从内存加载描述符 |
| `protobuf.loadfile(path)` | `.pb` 文件路径 | `true` | 从文件加载描述符 |
| `protobuf.encode(name, table, external)` | 消息全名；数据表；外部串标志 | 二进制串 | `external=true` 用外部字符串 |
| `protobuf.decode(name, bytes)` | 消息全名；二进制串 | table | 返回 1 个表（字段由 `decode_message` 压入） |
| `protobuf.enum(fullname, key)` | 枚举全名；名字或 ID | ID 或名字 | 双向转换，未找到返回 0 值 |
| `protobuf.enums()` | 无 | 枚举名数组 | 全部枚举全名 |
| `protobuf.messages()` | 无 | `{全名=短名}` | 全部消息 |
| `protobuf.services()` | 无 | table | 全部 service 定义 |
| `protobuf.fields(name)` | 消息全名 | `{字段=类型串}` | 反射字段类型 |
| `protobuf.option(option, enable)` | 选项名；开关 | 无 | `encode_default` / `use_mteatable` |
| `protobuf.clear()` | 无 | 无 | 清空 descriptor 与引用 |
| `protobuf.bind_cmd(cmd_id, short_name, fullname)` | 协议 ID；短名；全名 | 无 | 建立 cmd 映射 |
| `protobuf.pbcodec()` | 无 | codec 对象 | 创建自定义包头 codec |
| `protobuf.grpccodec()` | 无 | codec 对象 | 创建 gRPC codec |

---

## 3. 用法

### 3.1 加载描述符与编解码

`script/kernel/protobuf_mgr.lua` 的做法：

```lua
local protobuf = require("luapb")  -- kernel.lua 已加载，全局表 protobuf

protobuf.loadfile("./proto/proto.pb")
-- 或从内存：protobuf.load(bytes)

local bytes = protobuf.encode("package.LoginReq", { account = "alice", level = 10 })
local data = protobuf.decode("package.LoginReq", bytes)
log_info("account = {}, level = {}", data.account, data.level)
```

### 3.2 枚举双向转换

```lua
local id = protobuf.enum("zipkin.Kind", "CLIENT")   -- 名字 → ID
local name = protobuf.enum("zipkin.Kind", 1001)     -- ID → 名字
```

### 3.3 网络 codec

TCP / KCP 服务用 `pbcodec` 作为连接 codec：

```lua
-- script/network/tcp_server.lua / kcp_client.lua
self.codec = protobuf.pbcodec()
socket:set_codec(self.codec)
```

`pbcodec` 的 `encode` 参数顺序为 `session_id, cmd, flag, type, target_id, table`，业务通过 RPC 层封装调用，不直接拼包头。

### 3.4 gRPC codec

```lua
-- script/driver/etcd.lua / network/grpc_client.lua
local grpccodec = protobuf.grpccodec()
socket:set_codec(grpccodec)
```

### 3.5 反射与消息注册

`protobuf_mgr.lua` 遍历 descriptor 建立映射：

```lua
for _, name in pairs(protobuf.enums()) do
    -- 注册枚举
end
for full_name, name in pairs(protobuf.messages()) do
    -- 注册消息：protobuf.bind_cmd(msg_id, name, full_name)
end
```

### 3.6 注意事项

1. **先加载描述符**：`encode` / `decode` 前必须 `load` / `loadfile`，否则 `find_message` 返回空 → 抛 `"invalid pb cmd type"`。
2. **C 库名 `luapb`、全局表 `protobuf`**：`script/kernel.lua` 已 `require("luapb")`，业务直接用全局 `protobuf`。
3. **消息用全名**：`encode` / `decode` 第一个参数是 `package.MsgName`（含包名），不是短名。
4. **线程级 descriptor**：descriptor 与 cmd 映射是 `thread_local`，其他线程使用需各自加载描述符。
5. **默认不编码默认值**：字段值为 0 / 空时跳过（除非 `option("encode_default", true)`）；decode 会补默认值或 metatable。
6. **proto3 packed**：proto3 语法下数值型 repeated 字段自动 packed；`fields(name)` 可查字段类型。
7. **encode 深度与类型检查**：字段类型不符会抛 `"pb encode field: xxx expected ... got ..."`；嵌套 / map 需按定义的 Lua 结构传值。
8. **`pb_header` 的 crc8 字段**：结构体保留该字段但 `encode` 未计算校验值，跨系统对接时需注意。
9. **测试参考**：`server/test/feature/protobuf_test.lua` 覆盖编解码往返、枚举、极值与默认值。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/luapb/src/luapb.cpp` | `protobuf` 库注册入口、`pb_header` / `grpc_header`、`pbcodec` / `grpccodec`、编解码与查询函数 |
| `extend/luapb/src/luapb.h` | descriptor 解析、varint / wire type、字段编解码、map / repeated / oneof |
| `extend/luakit/include/lua_codec.h` | `codec_base` 抽象 |
| `script/kernel.lua` | `require("luapb")` 加载库 |
| `script/kernel/protobuf_mgr.lua` | 加载描述符、注册消息 / 枚举、cmd 绑定、编解码调度 |
| `script/network/{tcp,kcp,grpc}_client.lua`、`{tcp,kcp}_server.lua` | `pbcodec` / `grpccodec` 挂载 |
| `script/driver/{etcd,prometheus}.lua`、`feature/{chain,span}.lua` | gRPC、`protobuf.encode` / `enum` 的数据上报 |
| `server/test/feature/protobuf_test.lua` | Protobuf 功能测试用例 |

**调用链速查**

```text
require("luapb") → protobuf.loadfile(pb) → read_file_descriptor_set()
  └─ descriptor: messages / enums / services

独立编解码:
  protobuf.encode(name, table) → find_message → encode_message() → varint/LEN → string
  protobuf.decode(name, bytes) → decode_message() → table

网络:
  protobuf.bind_cmd(id, short, full) → pb_cmd_ids/names
  socket:set_codec(protobuf.pbcodec())
      └─ pbcodec.encode(): pb_header + 消息体
      └─ pbcodec.decode(): 解 header → 按 cmd_id 找消息 → 解字段
  grpccodec: grpc_header(compose + 网络序长度)
```
