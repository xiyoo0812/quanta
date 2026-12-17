# luatls 裁剪说明

基于 **Mbed TLS 4.3.0**（含 tf-psa-crypto），目标：保留全部密码组件 + TLS 1.2/1.3（HTTPS 客户端/服务端），去掉 DTLS 与 TLS 1.0/1.1。

## 1. 编译配置裁剪

### 1.1 `src/include/mbedtls/mbedtls_config.h`

原有手动关闭（本次裁剪前已改，保持不变）：

```c
#undef MBEDTLS_NET_C
#undef MBEDTLS_TIMING_C
#undef MBEDTLS_SSL_PROTO_DTLS
```

本次新增关闭（DTLS 相关）：

```c
#undef MBEDTLS_SSL_DTLS_ANTI_REPLAY
#undef MBEDTLS_SSL_DTLS_CLIENT_PORT_REUSE
#undef MBEDTLS_SSL_DTLS_CONNECTION_ID
#undef MBEDTLS_SSL_DTLS_HELLO_VERIFY
#undef MBEDTLS_SSL_COOKIE_C
```

### 1.2 配置里默认未启用（上游默认关闭，无需修改，但决定了对应文件可删）

- `MBEDTLS_MEMORY_BUFFER_ALLOC_C`、`MBEDTLS_THREADING_C`（`src/include/psa/crypto_config.h` 中保持注释）
- `MBEDTLS_MPS_ENABLE_TRACE`（`src/library/mps_common.h` 中保持注释）

### 1.3 TLS 1.0/1.1

Mbed TLS 4.x 已在源码中移除，配置里仅有 `MBEDTLS_SSL_PROTO_TLS1_2` / `MBEDTLS_SSL_PROTO_TLS1_3`，无需处理。

## 2. 按文件删除（10 个）

DTLS 专属：

- `src/library/ssl_cookie.c`
- `src/include/mbedtls/ssl_cookie.h`

当前配置下不参与编译、跨平台均为空的模块：

- `src/library/net_sockets.c`、`src/include/mbedtls/net_sockets.h`（`MBEDTLS_NET_C` 关闭，BIO 由 luatls 自己提供）
- `src/library/timing.c`、`src/include/mbedtls/timing.h`（`MBEDTLS_TIMING_C` 关闭）
- `src/library/memory_buffer_alloc.c`、`src/include/mbedtls/memory_buffer_alloc.h`（`MBEDTLS_MEMORY_BUFFER_ALLOC_C` 未启用）
- `src/library/threading.c`（`MBEDTLS_THREADING_C` 未启用）
- `src/library/mps_trace.c`（`MBEDTLS_MPS_ENABLE_TRACE` 未启用）

保留不动的配套头文件：`mbedtls/threading.h`、`library/threading_internal.h`、`library/mps_trace.h`（仍被其他模块 include）。

构建文件已同步：`luatls.mak`、`luatls.vcxproj`、`luatls.vcxproj.filters`。

## 3. 未删除但需知晓

- `ssl_tls.c`、`ssl_msg.c`、`ssl_client.c`、`ssl_tls12_*.c`、`ssl_misc.h`、`ssl.h` 中的 DTLS 逻辑以 `#if defined(MBEDTLS_SSL_PROTO_DTLS)` 形式存在，无独立文件；配置关闭后不参与编译，保留以便升级合并。
- `aesce.c`、`chacha20_neon.c`（ARM 平台）、`bignum_mod*.c`、`block_cipher.c` 等在当前 x64 配置编译为空，但换平台/配置会生效，不能删。

## 4. 后续升级 Mbed TLS 检查清单

1. 按 `temp/_upgrade/` 现有脚本（`download.py` → `stage.py` → `gen_mbedtls.py`）把新版源码同步到 `src/`。
2. 在新版 `mbedtls_config.h` 中重新确认第 1.1 节的 8 个 `#undef`（原有 3 个 + 本次 5 个），并保持 `MBEDTLS_SSL_PROTO_TLS1_2` / `TLS1_3`、`SSL_CLI_C`、`SSL_SRV_C` 开启；`crypto_config.h` / `mps_common.h` 保持第 1.2 节所列默认关闭项。
3. 若新版仍包含第 2 节的 10 个文件，重新删除（若新版拆分了新文件，按同样标准判断：对应配置宏已关闭且无引用即可删）。
4. 运行 `temp/_upgrade/sync_build.py` 重新生成 `.vcxproj` / `.vcxproj.filters` / `.mak` 的源文件清单。
5. 编译验证：Windows 编译 `luatls.vcxproj`；Linux 下 `make luatls`（`extend/luatls/luatls.mak`）。
