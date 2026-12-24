# 压缩与 ZIP（ZIP）

`zip` 是 Quanta 引擎的压缩与 ZIP 打包扩展库，承担两类职责：一是 **数据压缩**，提供 lz4 / gzip / zlib / zstd / snappy / deflate 六种算法的 encode / decode；二是 **ZIP 包内脚本加载**，把整个 zip 挂进 Lua 的搜索器，使 `require` / `dofile` / `loadfile` 直接从包内读取脚本，用于代码打包发布。库内部集成 miniz、lz4、zstd、snappy 四个 C 库，导出为全局表 `zip`。本文按 **原理 → API（C / LUA）→ 用法 → 文件引用参考** 四部分说明。

| 层级 | 主要文件 | 职责 |
| --- | --- | --- |
| C++ 扩展层 | `extend/luazip/src/luazip.cpp` | 注册 `zip` 库、压缩 / 解压函数、`zipcodec` 与 zip 加载 |
| C++ 封装层 | `extend/luazip/src/luazip.h` | `zip_file`（内存 zip 读取）、`zipcodec`（六种算法实现） |
| C++ 第三方库 | `src/lz4/`、`src/zstd/`、`src/miniz/`、`src/snappy/` | 各压缩算法本体；miniz 同时负责 zip 解析 |
| C++ 基础层 | `extend/luakit/include/lua_codec.h`、`lua_extend.h` | `codec_base` 抽象、`push_string` 外部字符串 |
| Lua 使用层 | `script/driver/prometheus.lua` | 使用 `snappy_encode` 压缩 Prometheus 指标数据 |
| Lua 测试 | `server/test/codec/zip_test.lua` | 六算法往返、空数据、性能与长度梯度测试 |

---

## 1. 原理

### 1.1 整体链路

`zip` 有两条独立的能力链：**压缩编解码**（无状态、基于线程级缓冲）与 **ZIP 内脚本加载**（替换 Lua 搜索路径）。

```mermaid
flowchart LR
    subgraph 压缩编解码
        A["zip.lz4_encode(data)"] --> B["zipcodec.encode_lz4()"]
        B --> C["线程级 luabuf 缓冲"]
        C --> D["push_string → Lua string"]
        E["zip.lz4_decode(enc)"] --> F["zipcodec.decode_lz4()"]
        F --> G["缓冲区扩容重试（×2 直到足够）"]
        G --> D
    end

    subgraph ZIP 脚本加载
        H["zip.load('app.zip')"] --> I["zip_file::open()<br/>整包读入内存"]
        I --> J["set_searchers(): 替换模块搜索器"]
        J --> K["require('a.b') → 点转目录分隔符<br/>按 package.path 逐段查找"]
        K --> L["mz_zip_reader_extract_to_heap"]
        L --> M["luaL_loadbufferx → 加载并执行"]
    end
```

关键设计点：

1. **线程级单例缓冲**：`lzbuf`（`luabuf`）、`zfile`（`zip_file`）、`zcodec`（`zipcodec`）都是 `thread_local`，无锁且跨调用复用缓冲。
2. **编解码返回 `(string)` 或 `(nil, errmsg)`**：成功返回压缩 / 解压后的字符串，失败返回 `nil` + 错误串。
3. **解压缓冲自动扩容**：lz4 / zlib / gzip / deflate 的解码以 `data_len * 16`（最小 64）起步，失败则翻倍重试，直到 `BUFFER_MAX`；zstd / snappy 用帧头里的已知长度直接分配。
4. **zip 加载替换搜索机制**：`zip.load()` 打开 zip 后，改写全局 `package.searchers`、`dofile`、`loadfile`，之后脚本从包内读取。

### 1.2 六种压缩算法

| 算法 | encode 函数 | decode 函数 | 默认 level | 底层实现 |
| --- | --- | --- | --- | --- |
| lz4 | `lz4_encode` | `lz4_decode` | 无 level 参数 | `LZ4_compress_default` / `LZ4_decompress_safe` |
| zstd | `zstd_encode(data, external, level)` | `zstd_decode` | `ZSTD_defaultCLevel()` | `ZSTD_compress` / `ZSTD_decompress` |
| gzip | `gzip_encode(data, external, level)` | `gzip_decode` | `MZ_DEFAULT_LEVEL` | 手写 gzip header + tdefl + CRC32 trailer |
| zlib | `zlib_encode(data, external, level)` | `zlib_decode` | `MZ_DEFAULT_LEVEL` | `tdefl` / `tinfl`（带 zlib 头） |
| deflate | `deflate_encode(data, external, level)` | `deflate_decode` | `MZ_DEFAULT_LEVEL` | `tdefl` / `tinfl`（raw，无头） |
| snappy | `snappy_encode(data, external, level)` | `snappy_decode` | snappy 默认 level | `RawCompress` / `RawUncompress` |

**参数位置**：`encode(data, external, level)` —— 第 1 参数是待压缩数据，第 2 参数 `external` 传给 `push_string`（是否用外部字符串），第 3 参数 `level` 是压缩级别（可省略）。`decode(data, external)` —— 第 2 参数同样是 `external`。`lz4_encode` / `lz4_decode` 也接受 external 参数。

> 测试文件用 `zip[name .. "_encode"](data)` 动态拼函数名调用，六种算法签名一致，`level` 可省略。

### 1.3 `zipcodec`：作为 codec 挂载

`zipcodec(tag)` 返回一个 `codec_base` 对象，按 `tag` 决定压缩算法，可挂到网络 / 存储驱动上做透明压缩：

| tag | encode 使用 | decode 使用 |
| --- | --- | --- |
| `"gzip"` | `encode_gzip` | `decode_gzip` |
| `"zlib"` | `encode_zlib` | `decode_zlib` |
| `"zstd"` | `encode_zstd` | `decode_zstd` |
| `"deflate"` | `encode_deflate` | `decode_deflate` |
| `"snappy"` | `encode_snappy` | `decode_snappy` |
| `"lz4"` | `encode_lz4` | `decode_lz4` |

```mermaid
flowchart LR
    A["Lua table"] --> B["上层 codec（如 jsoncodec）"]
    B --> C["zipcodec(tag)"]
    C -->|"encode()"| D["按 tag 压缩 → 网络/存储"]
    D -->|"decode()"| E["按 tag 解压"]
    E --> F["上层 codec 解码 → Lua table"]
```

`zipcodec` 只压缩字节流，不负责序列化；要存 table 需与 jsoncodec / luacodec 组合（codec 串联见 `script/driver/socket.lua` 的 `set_codec` 机制）。`script/driver/prometheus.lua` 中有一行注释 `self.codec = zipcodec("snappy")`，是这种用法的示例。

### 1.4 ZIP 脚本加载机制

`zip.load(zipfile)` 打开 zip（整包读入内存），然后改写 Lua 环境：

1. **模块搜索器** `set_searchers`：自定义 searcher 把模块名中的 `.` 换成目录分隔符，按 `package.path` 的候选模式逐段在 zip 内查找文件（`mz_zip_reader_locate_file`，大小写敏感）。
2. **`require`**：命中后 `mz_zip_reader_extract_to_heap` 解压，`luaL_loadbufferx` 编译，返回加载函数与文件名。
3. **`dofile` / `loadfile`**：被重写为从 zip 内读取（`load_zip_file` → `load_zip_data`），`dofile` 会立即调用，`loadfile` 返回函数（支持 env 参数）。

`zip.read(fname)` / `zip.exist(fname)` 分别用于直接读取包内文件和判断文件是否存在（都是大小写敏感）。

---

## 2. API

### 2.1 C 层 API

#### 2.1.1 库注册入口

```cpp
// extend/luazip/src/luazip.cpp
namespace luazip {
    bool zip_exist(cpchar fname);
    int zip_read(lua_State* L, cpchar fname);
    bool load_zip(lua_State* L, cpchar zipfile);
    inline codec_base* zip_codec(vstring tag);
    // 六种 *_encode / *_decode
    int open_luazip(lua_State* L);
}
extern "C" LUALIB_API int luaopen_luazip(lua_State* L);
```

- `open_luazip()` 注册全部函数并 `register_lib("zip", ...)`。
- 需 `require("luazip")` 动态加载。

#### 2.1.2 核心类

```cpp
// extend/luazip/src/luazip.h
class zip_file {
    bool open(const char* zfile);            // 整包读入内存 + mz_zip_reader_init_mem
    mz_zip_archive* archive();
};

class zipcodec : public codec_base {
    uint8_t* encode(lua_State* L, int index, size_t* len);   // 按 m_tag 分派
    uint8_t* decode(uint8_t* data, size_t* len);
    // encode_lz4/zlib/gzip/zstd/snappy/deflate 与对应 decode_*
};
```

| 类 / 方法 | 说明 |
| --- | --- |
| `zip_file::open` | 读取整个 zip 到 `m_zip_data`，用 `mz_zip_reader_init_mem` 初始化内存归档 |
| `zipcodec::encode` / `decode` | 按 `set_tag()` 设置的算法名分派到对应实现 |

### 2.2 Lua 层 API

#### 2.2.1 压缩 / 解压函数

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `zip.lz4_encode(data, external)` | 数据串；外部字符串标志 | `string` / `nil, errmsg` | lz4 压缩（无 level） |
| `zip.lz4_decode(data, external)` | 压缩串 | `string` / `nil, errmsg` | lz4 解压 |
| `zip.zstd_encode(data, external, level)` | 数据；外部串；级别 | `string` / `nil, errmsg` | zstd 压缩 |
| `zip.zstd_decode(data, external)` | 压缩串 | `string` / `nil, errmsg` | zstd 解压 |
| `zip.gzip_encode(data, external, level)` | 同上 | `string` / `nil, errmsg` | gzip 压缩（含 header / CRC32） |
| `zip.gzip_decode(data, external)` | 压缩串 | `string` / `nil, errmsg` | gzip 解压（校验 CRC32） |
| `zip.zlib_encode(data, external, level)` | 同 gzip_encode | `string` / `nil, errmsg` | zlib 压缩 |
| `zip.zlib_decode(data, external)` | 压缩串 | `string` / `nil, errmsg` | zlib 解压 |
| `zip.deflate_encode(data, external, level)` | 同 gzip_encode | `string` / `nil, errmsg` | raw deflate 压缩 |
| `zip.deflate_decode(data, external)` | 压缩串 | `string` / `nil, errmsg` | raw deflate 解压 |
| `zip.snappy_encode(data, external, level)` | 同 gzip_encode | `string` / `nil, errmsg` | snappy 压缩 |
| `zip.snappy_decode(data, external)` | 压缩串 | `string` / `nil, errmsg` | snappy 解压 |

#### 2.2.2 ZIP 包与 codec

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `zip.load(zipfile)` | zip 文件路径 | `boolean` | 打开包并接管 `require` / `dofile` / `loadfile` |
| `zip.exist(fname)` | 包内文件名 | `boolean` | 判断文件是否存在（大小写敏感） |
| `zip.read(fname)` | 包内文件名 | `string` / `nil` | 读取包内文件内容 |
| `zip.zipcodec(tag)` | 算法名字符串 | `codec_base` 对象 | 创建压缩 codec，见 §1.3 |

---

## 3. 用法

### 3.1 六算法压缩往返

```lua
local zip = require("luazip")

local data = "quanta zip test payload; " .. string.rep("hello world ", 32)
local enc = zip.zstd_encode(data)          -- 或 lz4/gzip/zlib/snappy/deflate
local dec = zip.zstd_decode(enc)
log_info("roundtrip = {}", dec == data)
```

指定压缩级别（zstd / gzip / zlib / deflate / snappy）：

```lua
local enc = zip.zstd_encode(data, false, 3)   -- level=3
```

### 3.2 失败处理

编解码失败返回 `nil, errmsg`：

```lua
local enc, err = zip.gzip_encode(data)
if not enc then
    log_err("compress failed: {}", err)
    return
end
```

### 3.3 作为 codec 挂载

```lua
local zcodec = zip.zipcodec("snappy")
-- 与序列化 codec 串联后挂到 socket / 存储驱动
-- 示例见 script/driver/socket.lua 的 set_codec 机制
```

`script/driver/prometheus.lua` 用 `snappy_encode` 压缩上报的指标数据。

### 3.4 从 ZIP 加载脚本

```lua
local zip = require("luazip")
zip.load("./app.zip")                 -- 接管 require / dofile / loadfile

-- 之后 require 会从 zip 内查找 a/b/c.lua（按 package.path 候选）
local mod = require("a.b.c")
local content = zip.read("config.json")
if zip.exist("data.bin") then
    -- ...
end
```

> `zip.load` 会**全局改写** `package.searchers`、`dofile`、`loadfile`，通常在启动阶段调用一次。

### 3.5 注意事项

1. **先 `require("luazip")`**：C 库名是 `luazip`，注册后全局表名是 `zip`（`register_lib("zip", ...)`）。
2. **返回值双形态**：成功返回字符串，失败返回 `nil, errmsg`；编解码高压场景建议 `pcall` 兜底。
3. **参数位置**：`encode(data, external, level)` / `decode(data, external)`，`external` 控制是否用外部字符串；level 可省略。
4. **lz4 已知缺陷**：测试文件标注 lz4 在空串 decode 返回 `nil`、高频 / 大数据 encode / decode 可能触发 C 层 "block too big" 崩溃；生产慎用，优先 zstd / snappy（测试标记为 STABLE_ALGOS）。
5. **缓冲上限 `BUFFER_MAX`**：所有解压结果必须小于 `luakit::BUFFER_MAX`，超限返回失败；解压缓冲从 `data_len * 16` 起翻倍重试。
6. **gzip 校验 CRC32**：`gzip_decode` 会校验 trailer 中的 CRC32，数据损坏会解码失败。
7. **zip 查找大小写敏感**：`zip.exist` / `zip.read` 与 searcher 都用 `MZ_ZIP_FLAG_CASE_SENSITIVE`。
8. **`zip.load` 是全局副作用**：改写 `require` / `dofile` / `loadfile`，影响整个 Lua 环境；重复调用会重设搜索器。
9. **测试参考**：`server/test/codec/zip_test.lua` 覆盖六算法往返、空数据、性能横向对比与长度梯度（zstd / snappy）。

---

## 4. 文件引用参考

| 文件 | 作用 |
| --- | --- |
| `extend/luazip/src/luazip.cpp` | `zip` 库注册入口；六种编解码函数、`zipcodec`、zip 加载与搜索器改写 |
| `extend/luazip/src/luazip.h` | `zip_file`（内存 zip）与 `zipcodec`（六算法实现） |
| `extend/luazip/src/lz4/`、`zstd/`、`miniz/`、`snappy/` | 压缩算法与 zip 解析第三方库 |
| `extend/luazip/luazip.lmak`、`luazip.mak`、`luazip.vcxproj` | zip 模块构建配置 |
| `extend/luakit/include/lua_codec.h` | `codec_base` 抽象，供 `zipcodec` 继承 |
| `extend/luakit/include/lua_extend.h` | `push_string()` 外部字符串处理 |
| `script/driver/prometheus.lua` | `require("luazip")` 与 `snappy_encode` 压缩指标数据 |
| `server/test/codec/zip_test.lua` | 六算法往返、空数据、性能与长度梯度测试 |

**调用链速查**

```text
require("luazip")
  └─ 压缩: zip.<algo>_encode(data, external, level)
      └─ zipcodec.encode_<algo>() → luabuf → push_string → Lua string
      └─ 解压: zip.<algo>_decode(data) → decode_<algo>()（缓冲翻倍重试）

  codec 模式:
      zipcodec(tag) → codec_base::encode/decode → 按 tag 分派算法

  ZIP 加载:
      zip.load(path) → zip_file::open()（整包读入内存）
          └─ set_searchers(): require 从包内找模块 → loadbufferx
          └─ 重写 dofile / loadfile → load_zip_file() → load_zip_data()
      zip.read() / zip.exist() → mz_zip_reader_*（大小写敏感）
```
