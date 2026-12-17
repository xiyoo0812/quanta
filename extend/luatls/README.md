# luatls 裁剪说明

基于 **Mbed TLS 4.3.0**（含 tf-psa-crypto），目标：保留密码原语 + HTTPS 客户端（TLS 1.2/1.3），去掉 DTLS、TLS 1.0/1.1、TLS 服务端及未使用的算法/功能。

## 1. 编译配置裁剪

### 1.1 `src/include/mbedtls/mbedtls_config.h`

原有手动关闭（裁剪前已改，保持不变）：

```c
#undef MBEDTLS_NET_C
#undef MBEDTLS_TIMING_C
#undef MBEDTLS_SSL_PROTO_DTLS
```

本次关闭：

```c
/* DTLS / cookie */
#undef MBEDTLS_SSL_DTLS_ANTI_REPLAY
#undef MBEDTLS_SSL_DTLS_CLIENT_PORT_REUSE
#undef MBEDTLS_SSL_DTLS_CONNECTION_ID
#undef MBEDTLS_SSL_DTLS_HELLO_VERIFY
#undef MBEDTLS_SSL_COOKIE_C
/* TLS 服务端 */
#undef MBEDTLS_SSL_SRV_C
#undef MBEDTLS_SSL_CACHE_C
#undef MBEDTLS_SSL_TICKET_C
/* 未使用的功能 */
#undef MBEDTLS_PKCS7_C
#undef MBEDTLS_X509_CREATE_C
#undef MBEDTLS_X509_CRT_WRITE_C
#undef MBEDTLS_X509_CSR_WRITE_C
#undef MBEDTLS_X509_CRL_PARSE_C
#undef MBEDTLS_X509_CSR_PARSE_C
#undef MBEDTLS_DEBUG_C
#undef MBEDTLS_VERSION_C
#undef MBEDTLS_VERSION_FEATURES
#undef MBEDTLS_KEY_EXCHANGE_PSK_ENABLED
#undef MBEDTLS_KEY_EXCHANGE_ECDHE_PSK_ENABLED
#undef MBEDTLS_SSL_TLS1_3_KEY_EXCHANGE_MODE_PSK_ENABLED
#undef MBEDTLS_SSL_TLS1_3_KEY_EXCHANGE_MODE_PSK_EPHEMERAL_ENABLED
#undef MBEDTLS_SSL_SESSION_TICKETS
#undef MBEDTLS_SSL_CONTEXT_SERIALIZATION
#undef MBEDTLS_SSL_KEYING_MATERIAL_EXPORT
#undef MBEDTLS_SSL_RENEGOTIATION
#undef MBEDTLS_SSL_MAX_FRAGMENT_LENGTH
```

保留的关键项：`SSL_CLI_C`、`SSL_PROTO_TLS1_2/TLS1_3`、`SSL_ALPN`、`SSL_SERVER_NAME_INDICATION`、`SSL_TLS1_3_KEY_EXCHANGE_MODE_EPHEMERAL_ENABLED`、`KEY_EXCHANGE_ECDHE_RSA/ECDSA_ENABLED`、`X509_CRT_PARSE_C`、`X509_USE_C`、`X509_RSASSA_PSS_SUPPORT`、`ERROR_C`。`MBEDTLS_SSL_KEEP_PEER_CERTIFICATE` 为 TLS 1.3 编译所必需，不能关。

### 1.2 `src/include/psa/crypto_config.h`

关闭（注释掉对应 `#define`）未使用的 PSA 算法/曲线/密钥类型：

- 算法：`CCM_STAR_NO_TAG`、`CMAC`、`CFB`、`OFB`、`PBKDF2_AES_CMAC_PRF_128`、`RIPEMD160`、`RSA_OAEP`、`SHA_224`、`SHA3_224/256/384/512`、`SHAKE128/256`、`STREAM_CIPHER`、`TLS12_PSK_TO_MS`、`TLS12_ECJPAKE_TO_PMS`、`JPAKE`、`FFDH`
- 曲线：`BRAINPOOL_P_R1_256/384/512`、`MONTGOMERY_448`、`SECP_K1_256`、`SECP_R1_521`（保留 `SECP_R1_256/384`、`MONTGOMERY_255`）
- DH：`DH_RFC7919_2048/3072/4096/6144/8192` 及 `KEY_TYPE_DH_*`
- 密钥类型：`KEY_TYPE_ARIA`、`KEY_TYPE_CAMELLIA`
- 库选项：`MBEDTLS_LMS_C`、`MBEDTLS_NIST_KW_C`、`MBEDTLS_SELF_TEST`、`MBEDTLS_PK_WRITE_C`、`MBEDTLS_PEM_WRITE_C`、`MBEDTLS_PK_PARSE_EC_EXTENDED`、`MBEDTLS_PK_PARSE_EC_COMPRESSED`、`MBEDTLS_HMAC_DRBG_C`、`MBEDTLS_ASN1_WRITE_C`

保留：`AES/CBC/CTR/ECB/GCM/CCM/CHACHA20_POLY1305`、`SHA_1/256/384/512`、`MD5`、`HMAC`、`HKDF/HKDF_EXTRACT/HKDF_EXPAND`、`PBKDF2_HMAC`、`TLS12_PRF`、`RSA_PKCS1V15_CRYPT/SIGN`、`RSA_PSS`、`ECDH/ECDSA`、`CTR_DRBG`、`PSA_CRYPTO/STORAGE/ITS`、`PKCS5`、`MD_C`、`PK_C/PK_PARSE_C`、`PEM_PARSE_C`、`ASN1_PARSE_C`、`BASE64`、`AESNI/AESCE`、`ECP_NIST_OPTIM`、`HAVE_ASM`。

### 1.3 TLS 1.0/1.1

Mbed TLS 4.x 已在源码中移除，仅有 `MBEDTLS_SSL_PROTO_TLS1_2` / `TLS1_3`，无需处理。

### 1.4 上游默认未启用

`MBEDTLS_MEMORY_BUFFER_ALLOC_C`、`MBEDTLS_THREADING_C`（`crypto_config.h` 保持注释）、`MBEDTLS_MPS_ENABLE_TRACE`（`mps_trace.h`/`mps_common.h` 保持注释）。

## 2. 源文件处理策略：只改配置，不删文件

为便于后续升级 Mbed TLS，**不删除任何源文件**，保持 `src/` 与上游目录结构一致：

- 关闭配置后，对应功能所在源文件会自动编译为空（如 `ssl_tls12_server.c`、`pkcs7.c`、`x509write*.c`、`net_sockets.c`、`timing.c`、`threading.c`、`mps_trace.c`、`ssl_cookie.c` 等），不产生任何符号和代码体积；
- 工程文件（`luatls.mak`、`luatls.vcxproj`、`luatls.vcxproj.filters`）保持完整源文件清单，由 lmake 生成；
- 升级时只需重新同步源码并复用本配置即可，无需重新维护删除清单。

## 3. 需知晓

- `ssl_tls.c`、`ssl_msg.c`、`ssl_client.c`、`ssl_tls12_client.c`、`ssl_misc.h`、`ssl.h` 等文件中的 DTLS/服务端逻辑由配置宏屏蔽，不参与编译。
- `MBEDTLS_SSL_KEEP_PEER_CERTIFICATE` 为 TLS 1.3 编译所必需，不能关。
- `AESNI`、`ECP_NIST_OPTIM`、`HAVE_ASM` 影响性能，保留。

## 4. 后续升级 Mbed TLS 检查清单

1. 按 `temp/_upgrade/` 现有脚本（`download.py` → `stage.py` → `gen_mbedtls.py`）同步新版源码到 `src/`（完整文件，不做删除）。
2. 在新版配置中恢复第 1.1 / 1.2 节所列关闭项（`mbedtls_config.h` 用 `#undef`，`crypto_config.h` 注释掉对应 `#define`），保持 `SSL_PROTO_TLS1_2/TLS1_3`、`SSL_CLI_C`、`X509_CRT_PARSE_C`、`ERROR_C` 开启。
3. 若新版调整了宏名或新增依赖，按编译器 `#error` 提示微调配置。
4. `lmake`（`./bin/lua.exe ./tools/lmake/lmake.lua .`）重新生成工程文件。
5. 编译验证：Windows 编译 `luatls.vcxproj`；Linux 下 `make luatls`；并实测 Lua 侧密码原语与 HTTPS 访问。
