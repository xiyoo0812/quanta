# 加密与安全（TLS）

`tls` 是 Quanta 引擎的密码学与 TLS 扩展库，承担两类职责：一是**基础密码学工具**——哈希（MD5 / SHA1 / SHA256 / SHA512）、HMAC、PBKDF2、Base64、CRC、XXTEA、RSA 加解密与签名验签；二是 **TLS 加密通道**——`tlscodec` 作为 codec 挂到 socket 上，完成 TLS 握手与数据流加解密。库内部基于 **Mbed TLS**（含 PSA Crypto API），导出为全局表 `tls`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/luatls/src/luatls.cpp` | 注册 `tls` 库、哈希 / HMAC / PBKDF2 / Base64 / CRC / XXTEA 函数、RSA / tlscodec 类 |
| C++ 封装层 | `extend/luatls/src/luatls.h` | `lua_rsa_key`（RSA 加解密 / 签名）、`tlscodec`（TLS 通道）、PSA 密钥加载 |
| C++ 第三方库 | `src/include/mbedtls/`、`src/library/`、`src/include/psa/` | Mbed TLS 与 PSA Crypto 本体 |
| C++ 扩展工具 | `extend/luatls/src/extend/crc.c`、`xxtea.c` | CRC8/16/32/64 与 XXTEA 算法 |
| Lua 使用层 | `script/driver/{mongo,mysql,pgsql,redis,socketls}.lua` | 数据库认证哈希、Redis CRC16 槽位、TLS socket 握手 |
| Lua 测试 | `server/test/codec/tls_test.lua` | 哈希 / Base64 / HMAC / PBKDF2 / CRC / RSA 用例 |

---

## 1. 原理

### 1.1 整体链路

`tls` 的两条能力链彼此独立：静态工具函数（一次调用一次结果）与 `tlscodec`（有状态、挂到连接上的流式加解密）。

```mermaid
flowchart LR
    subgraph 基础密码学 无状态
        A["tls.sha256(data)"] --> B["psa_hash_compute()"]
        A2["tls.hmac_sha256(key, data)"] --> B2["load_psa_key + psa_mac_compute"]
        A3["tls.pbkdf2_sha256(pwd, salt, iter)"] --> B3["psa_key_derivation_*"]
        A4["tls.md5(data, hex)"] --> B4["mbedtls_md → tohex()"]
        B --> C["线程级 luabuf → push_string → Lua string"]
        B2 --> C
        B3 --> C
        B4 --> C
    end

    subgraph RSA 有状态对象
        D["tls.rsa_key()"] --> E["set_pubkey / set_prikey<br/>base64 DER → PSA key"]
        E --> F["encrypt / decrypt（分块 PKCS1V15）"]
        E --> G["sign / verify（SHA256 + PKCS1V15）"]
    end

    subgraph TLS 通道 有状态 codec
        H["tls.tlscodec(host, protos)"] --> I["init_conf: 客户端校验CA / 服务端加载证书"]
        I --> J["encode: 握手 or mbedtls_ssl_write"]
        I --> K["decode: 握手 + mbedtls_ssl_read → 下层 codec"]
        J --> L["ssl_send_cb → m_outbuf → socket"]
        K --> M["ssl_recv_cb ← m_slice ← socket"]
    end
```

关键设计点：

1. **初始化在库加载时**：`luaopen_luatls` 先调 `init_mbedtls_globals()`（`psa_crypto_init` + 初始化证书 / 密钥上下文），再注册库。`clean()` 可释放全局资源。
2. **二进制返回 + 复用缓冲**：哈希 / HMAC / PBKDF2 / Base64 返回二进制字符串，输出写到 `thread_local luabuf ltbuf`。`push_string(..., index=2/3/4)` 的 `external` 标志由后续参数控制，**连续调用会覆盖同一缓冲**——需要保留结果应尽快拷贝或用 `md5(data, true)` 的 hex 形式。
3. **PSA Crypto 统一密钥管理**：HMAC / PBKDF2 / RSA 都通过 `load_psa_key()` 导入密钥并指定算法 / 用途，用完 `psa_destroy_key()`。
4. **TLS 无阻塞 I/O**：`tlscodec` 用 `ssl_send_cb` / `ssl_recv_cb` 把 Mbed TLS 的读写接到内存缓冲（`m_outbuf` / `m_slice`），不直接操作 socket——由上层 socket 驱动搬运字节，握手未完成返回 `WANT_READ`。

### 1.2 返回值形态

| 类别 | 函数 | 返回 |
| --- | --- | --- |
| 哈希 | `md5` / `sha1` / `sha256` / `sha512` | 二进制字符串（16 / 20 / 32 / 64 字节）；`md5(data, true)` 返回 32 字符 hex 串 |
| HMAC | `hmac_sha1` / `hmac_sha256` / `hmac_sha512` | 二进制串（20 / 32 / 64 字节） |
| PBKDF2 | `pbkdf2_sha1` / `pbkdf2_sha256` | 二进制串（20 / 32 字节） |
| Base64 | `b64_encode` / `b64_decode` | 字符串 |
| CRC | `crc8` / `crc8_msb` / `crc16` / `crc32` / `crc64` | `integer` |
| XXTEA | `xxtea_encode` / `xxtea_decode` | 字符串（外部字符串，GC 时用 `free` 释放） |
| RSA | `encrypt` / `decrypt` / `sign` / `verify` | 字符串 / `boolean`（verify） |

> 测试明确指出：`tls.md5` 的二进制返回值与 `luakit.hex_encode` 都使用复用的静态缓冲，**连续调用会互相覆盖**。取 hex 推荐直接 `tls.md5(data, true)`，它走 `tohex()` 生成独立字符串。

### 1.3 哈希的 hex 选项

`md5(data, hex)` 的第二参数为 `true` 时，`tohex()` 把 16 字节摘要转成 32 字符小写 hex 串。`tohex()` 对 ≤127 字节用栈缓冲，更大时用 userdata；通过 `push_string(..., index=3)` 控制外部字符串。

只有 `md5` 提供 hex 选项；`sha1` / `sha256` / `sha512` / HMAC / PBKDF2 只返回二进制。需要 hex 时可配合 `luakit.hex_encode`，但注意缓冲复用问题（见 §1.2）。

### 1.4 RSA 密钥与分块

`lua_rsa_key`（`luatls.h`）的 RSA 用法：

- **密钥格式**：`set_pubkey(pem)` / `set_prikey(pem)` 接受 **base64 DER**（不带 PEM header / 换行），内部 `mbedtls_base64_decode` 解成 DER 后导入 PSA。
- **多密钥槽**：pubkey 导入两个 key——`enc_key`（`RSA_PKCS1V15_CRYPT`）与 `verify_key`（`RSA_PKCS1V15_SIGN(SHA256)`）；prikey 导入 `dec_key` 与 `sign_key`，并从私钥导出公钥。
- **分块加解密**：`encrypt` 每块明文最长 `rsa_sz - 11`（PKCS1V15 padding），`decrypt` 每块密文 `rsa_sz`，循环处理长数据（`rsa_sz = (key_bits + 7) / 8`）。
- **签名 / 验签**：先算 SHA256 摘要，再 `psa_sign_hash` / `psa_verify_hash`（PKCS1V15），`verify` 返回 boolean。

> `rsa_key()` 的 C 函数 `lrsa_key` 忽略传入参数，直接 `new lua_rsa_key()`，因此调用时无需传 PEM；密钥通过 `set_pubkey` / `set_prikey` 设置。

### 1.5 tlscodec 与 socket 集成

`tlscodec(hostname, protos, is_server)` 创建 TLS 通道 codec，`is_server` 默认为 false（客户端）：

| 角色 | 配置 | 前置条件 |
| --- | --- | --- |
| 客户端 | `conf_authmode(VERIFY_REQUIRED)` + `ca_chain(TL_SSL_CLICERT)` | 先 `init_cas(cafile)` 加载 CA；必须给 hostname |
| 服务端 | `conf_authmode(VERIFY_NONE)` + `own_cert(TL_SSL_SRVCERT, TL_SSL_PKEY)` | 先 `init_cert(certfile, keyfile)`；不校验客户端证书 |

`script/driver/socketls.lua` 的握手流程：

```mermaid
sequenceDiagram
    participant S as Socketls
    participant T as tlscodec
    participant Net as socket

    S->>S: __static(): tls.init_cas(CAFILE)
    S->>T: tls.tlscodec(host_name, alpn_protos)
    S->>T: 设置 tls_handshaked 回调
    S->>S: set_codec(tlscodec) + send_data()
    Net->>T: decode(): 握手数据
    T->>T: tls_handshake() → is_handshake
    T-->>S: isfinish() 判定
    alt 握手完成
        S->>S: tls_handshake = true → 回调响应 → on_tls_handshaked()
        S->>S: set_codec(httpccodec()) 切到业务 codec
    else 未完成
        S->>Net: send_data() 继续握手
    end
```

`tlscodec` 的 codec 链：`set_codec(inner)` 设置下层业务 codec（如 HTTP）。握手完成后，`encode` 把业务数据 `mbedtls_ssl_write` 加密后经 `m_outbuf` 送出；`decode` 把收到的数据 `mbedtls_ssl_read` 解密后交给 `m_hcodec` 解析。`isfinish()` 返回握手是否完成，完成时额外返回协商的 ALPN 协议串。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/luatls/src/luatls.cpp
namespace luatls {
    int open_ltls(lua_State* L);
    void init_mbedtls_globals();      // psa_crypto_init + 证书/密钥上下文初始化
    void cleanup_mbedtls_globals();
}
extern "C" LUALIB_API int luaopen_luatls(lua_State* L);  // 先 init_mbedtls_globals
```

`open_ltls()` 注册全部函数、`lua_rsa_key` / `tlscodec` 类，`register_lib("tls", ...)` 设为全局。需 `require("luatls")` 动态加载。

#### 2.1.2 核心类

```cpp
// extend/luatls/src/luatls.h
class lua_rsa_key {
    bool set_pubkey(std::string_view pem);   // base64 DER → enc_key + verify_key
    bool set_prikey(std::string_view pem);   // base64 DER → dec_key + sign_key
    int encrypt(lua_State* L, std::string_view value);
    int decrypt(lua_State* L, std::string_view value);
    int sign(lua_State* L, std::string_view value);
    int verify(lua_State* L, std::string_view value, std::string_view sig);
};

class tlscodec : public codec_base {
    uint8_t* encode(lua_State* L, int index, size_t* len) override;
    size_t decode(lua_State* L) override;
    int isfinish(lua_State* L);                 // 握手状态 [+ ALPN]
    void set_codec(codec_base* codec);          // 设置下层业务 codec
    void init_tls(lua_State* L, cpchar hostname, cpchar protos, bool is_server);
};
```

| 方法 | 关键实现 | 说明 |
| --- | --- | --- |
| `lua_rsa_key::set_pubkey` | base64 decode → `load_psa_key` ×2 | 失败返回 `false` |
| `encrypt` / `decrypt` | `psa_asymmetric_encrypt/decrypt`，逐块 | 块大小 `rsa_sz-11` / `rsa_sz` |
| `sign` / `verify` | SHA256 摘要 + `psa_sign_hash` / `psa_verify_hash` | verify 返回 boolean |
| `tlscodec::encode` | 首次触发握手，否则 `mbedtls_ssl_write` | 经 `m_outbuf` 输出密文 |
| `tlscodec::decode` | 握手 or `mbedtls_ssl_read` → 下层 codec | 数据不全抛 `http text not full` |
| `init_conf` | 客户端 VERIFY_REQUIRED / 服务端 VERIFY_NONE | 见 §1.5 |

### 2.2 Lua 层 API

#### 2.2.1 哈希 / HMAC / PBKDF2

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `tls.md5(data, hex)` | 数据串；`hex=true` 返回 hex | 16 字节二进制 / 32 字符 hex | 二进制结果用复用缓冲 |
| `tls.sha1(data)` | 数据串 | 20 字节二进制 | PSA SHA1 |
| `tls.sha256(data)` | 数据串 | 32 字节二进制 | PSA SHA256 |
| `tls.sha512(data)` | 数据串 | 64 字节二进制 | PSA SHA512 |
| `tls.hmac_sha1(key, data)` | 密钥；数据 | 20 字节二进制 | — |
| `tls.hmac_sha256(key, data)` | 密钥；数据 | 32 字节二进制 | — |
| `tls.hmac_sha512(key, data)` | 密钥；数据 | 64 字节二进制 | — |
| `tls.pbkdf2_sha1(pwd, salt, iter)` | 密码；盐；迭代次数 | 20 字节二进制 | — |
| `tls.pbkdf2_sha256(pwd, salt, iter)` | 密码；盐；迭代次数 | 32 字节二进制 | — |

#### 2.2.2 Base64 / CRC / XXTEA / 全局管理

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `tls.b64_encode(data)` | 数据串 | Base64 字符串 | mbedtls_base64_encode |
| `tls.b64_decode(data)` | Base64 串 | 解码字符串 | mbedtls_base64_decode |
| `tls.crc8(data)` / `crc8_msb(data)` | 数据串 | `integer` | LSB / MSB 两种 |
| `tls.crc16(data)` | 数据串 | `integer` | Redis 槽位计算使用 |
| `tls.crc32(data)` | 数据串 | `integer` | — |
| `tls.crc64(data)` | 数据串 | `integer`（int64） | — |
| `tls.xxtea_encode(key, data)` | 密钥；数据 | 密文串 | XXTEA，外部字符串（free 释放） |
| `tls.xxtea_decode(key, data)` | 密钥；密文 | 明文串 | XXTEA |
| `tls.clean()` | 无 | 无 | 释放 mbedtls 全局资源 |

#### 2.2.3 RSA 对象 `tls.rsa_key()`

| 方法 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `tls.rsa_key()` | 无（参数被忽略） | `lua_rsa_key` 对象 | 创建 RSA 对象 |
| `key:set_pubkey(pem)` | base64 DER 公钥 | `boolean` | 设置加密 / 验签公钥 |
| `key:set_prikey(pem)` | base64 DER 私钥 | `boolean` | 设置解密 / 签名私钥（同时导出公钥） |
| `key:encrypt(data)` | 明文 | 密文串 | PKCS1V15，分块 |
| `key:decrypt(data)` | 密文 | 明文串 | PKCS1V15，分块 |
| `key:sign(data)` | 数据 | 签名串 | SHA256 + PKCS1V15 |
| `key:verify(data, sig)` | 数据；签名 | `boolean` | 验签 |

#### 2.2.4 TLS 配置与 codec

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `tls.init_cas(cafile)` | CA 证书文件路径 | 无 | 客户端加载信任链（仅首次生效） |
| `tls.init_cert(certfile, keyfile)` | 证书；私钥路径 | 无 | 服务端加载证书，校验密钥匹配 |
| `tls.tlscodec(hostname, protos, is_server)` | 主机名；ALPN 协议串；是否服务端（默认 false） | `tlscodec` 对象 | 创建 TLS 通道 codec；客户端必须给 hostname |
| `codec:isfinish()` | 无 | `boolean` / `boolean, alpn` | 握手状态，完成时带 ALPN |
| `codec:set_codec(inner)` | 下层 codec | 无 | 设置握手后的业务 codec |
| `tlscodec.tls_handshaked` | Lua 回调属性 | — | 握手完成时由业务设置并调用（见 §3.4） |

---

## 3. 用法

### 3.1 哈希与 hex

```lua
local tls = require("luatls")

local bin = tls.sha256("hello")              -- 32 字节二进制串
log_info("sha256 len = {}", #bin)

local hex = tls.md5("123456", true)          -- "e10adc3949ba59abbe56e057f20f883e"
local raw = tls.md5("123456")                -- 16 字节二进制（复用缓冲，尽快用）
```

### 3.2 Base64 / HMAC / PBKDF2 / CRC

```lua
local enc = tls.b64_encode("raw bytes")
local dec = tls.b64_decode(enc)              -- 往返还原

local mac = tls.hmac_sha256("secret", "message")   -- 32 字节
local key = tls.pbkdf2_sha256("passwd", salt, 1000) -- 32 字节

local slot = tls.crc16("user_key") % 16384    -- Redis 槽位（driver/redis.lua 用法）
```

### 3.3 RSA 加解密与签名

```lua
local key = tls.rsa_key()
key:set_pubkey(PUB_BASE64_DER)                -- base64 DER，不带 PEM header
key:set_prikey(PRI_BASE64_DER)

local cipher = key:encrypt("hello rsa")
local plain = key:decrypt(cipher)             -- "hello rsa"

local sig = key:sign("payload")
local ok = key:verify("payload", sig)         -- true
```

### 3.4 TLS 客户端连接

`script/driver/socketls.lua` 的握手流程（简化）：

```lua
local tls = require("luatls")
tls.init_cas("./data/cacert.pem")             -- 通常在 __static() 中调用一次

local tlscodec = tls.tlscodec(host_name, alpn_protos)  -- 客户端
tlscodec.tls_handshaked = function()
    -- 握手完成回调：唤醒等待的协程
end
socket:set_codec(tlscodec)
-- 连接后 send_data() 触发握手，isfinish() 判定完成
if tlscodec.isfinish() then
    socket:set_codec(luabus.httpccodec())     -- 切回业务 codec
end
```

服务端需先 `tls.init_cert(cert, key)`，并用 `tls.tlscodec(nil, protos, true)` 创建服务端 codec。

### 3.5 数据库认证中的应用

工程里的真实调用：

```lua
-- driver/mongo.lua：SCRAM 认证
local password = tls.md5(user .. ":mongo:" .. pwd, true)  -- hex
local hmac = tls.hmac_sha1(password, nonce)
local digest = tls.pbkdf2_sha1(password, salt, 1000)

-- driver/pgsql.lua：MD5 认证
local digest = tls.md5(pwd .. user, true)

-- driver/mysql.lua：mysql_native_password
local sha = tls.sha1(pwd)
```

### 3.6 注意事项

1. **先 `require("luatls")`**：C 库名是 `luatls`，注册后全局表名是 `tls`（`register_lib("tls", ...)`）。
2. **二进制结果用复用缓冲**：哈希 / HMAC / PBKDF2 / Base64 的输出写到线程级 `luabuf`，连续调用会覆盖；需保留请尽快拷贝，或 `md5(data, true)` 取 hex。
3. **只有 md5 有 hex 选项**：其他哈希需 hex 时用 `luakit.hex_encode`，但同样有缓冲复用问题。
4. **RSA PEM 是 base64 DER**：`set_pubkey` / `set_prikey` 接受不带 header 的 base64 DER 文本；带换行 / header 的标准 PEM 需先转换，测试用 `pcall` 保护。
5. **RSA 加解密分块**：明文块上限 `rsa_sz - 11`（PKCS1V15），长数据自动分块；签名固定用 SHA256。
6. **初始化顺序**：TLS 客户端先 `init_cas`，服务端先 `init_cert`；证书只在首次设置时加载（`init_cas` 判断 `TL_SSL_CLICERT.raw.len == 0`）。
7. **握手是异步的**：`tlscodec` 靠 `WANT_READ` 推进，业务需挂 `tls_handshaked` 回调并用 `isfinish()` 判定，未完成前继续 `send_data()`。
8. **客户端强制校验、服务端不校验**：`init_conf` 客户端 `VERIFY_REQUIRED`、服务端 `VERIFY_NONE`；客户端必须提供 hostname 用于 SNI 与证书校验。
9. **测试参考**：`server/test/codec/tls_test.lua` 覆盖哈希长度、md5 hex、Base64 往返、HMAC / PBKDF2、CRC 与 RSA 加解密 / 签名验签。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/luatls/src/luatls.cpp` | `tls` 库注册入口；哈希 / HMAC / PBKDF2 / Base64 / CRC / XXTEA 函数、RSA / tlscodec 创建 |
| `extend/luatls/src/luatls.h` | `lua_rsa_key`（RSA 加解密 / 签名）、`tlscodec`（TLS 通道）、PSA 密钥加载 |
| `extend/luatls/src/extend/crc.c`、`xxtea.c` | CRC8/16/32/64 与 XXTEA 算法实现 |
| `extend/luatls/src/include/mbedtls/`、`src/library/`、`src/include/psa/` | Mbed TLS 与 PSA Crypto 第三方库 |
| `extend/luatls/luatls.lmak`、`luatls.mak`、`luatls.vcxproj` | tls 模块构建配置 |
| `extend/luakit/include/lua_codec.h` | `codec_base` 抽象，供 `tlscodec` 继承 |
| `script/driver/socketls.lua` | TLS socket：`init_cas`、`tlscodec` 创建、握手回调与 codec 切换 |
| `script/driver/mongo.lua`、`mysql.lua`、`pgsql.lua` | 数据库认证中的 md5 / sha1 / hmac / pbkdf2 使用 |
| `script/driver/redis.lua` | `crc16` 计算 Redis 槽位 |
| `server/test/codec/tls_test.lua` | 密码学功能测试用例 |

**调用链速查**

```text
require("luatls") → luaopen_luatls() → init_mbedtls_globals()

哈希/HMAC/PBKDF2:
  tls.sha256(data) → psa_hash_compute() → luabuf → Lua string
  tls.hmac_sha256(key, data) → load_psa_key + psa_mac_compute
  tls.pbkdf2_sha256(pwd, salt, iter) → psa_key_derivation_*

RSA:
  tls.rsa_key() → set_pubkey/set_prikey (base64 DER → PSA key)
    └─ encrypt/decrypt → psa_asymmetric_encrypt/decrypt（分块）
    └─ sign/verify → SHA256 + psa_sign_hash/psa_verify_hash

TLS 通道:
  init_cas/init_cert → 加载证书
  tls.tlscodec(host, protos, is_server) → init_conf + ssl_setup
    └─ encode → mbedtls_ssl_write → ssl_send_cb → m_outbuf
    └─ decode → ssl_recv_cb ← m_slice → mbedtls_ssl_read → m_hcodec
    └─ isfinish() 判定握手完成
```
