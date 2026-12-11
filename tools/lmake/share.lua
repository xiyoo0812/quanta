--share.lmak

--标准库版本
--gnu99/gnu11/gnu17
STDC = "gnu99"

--c++11/c++14/c++17/c++20/c++23
STDCPP = "c++20"

--是否生效
ENABLE = true

--忽略的项目group
IGNORE_GROUP = nil

--忽略的编译警告
--平台只分两类：WINDOWS走MSVC警告编号，NWINDOWS走gcc/clang的-Wno-警告名
--BASE(share.lua) + EXTEND(项目.lmak) 两个表合并后生效；项目只需追加 *_EXTEND
WINDOWS_WARN_IGNORES = {
    "4018", --有符号/无符号比较
    "4100", --未使用的参数(含赋值未使用)
    "4189", --未使用的变量(含赋值未使用)
    "4244", --数值转换可能丢失数据(int转char/short等)
    "4505", --未使用的静态函数
}

--项目级追加的MSVC警告编号(写数字即可，4100/C4100都可以)
WINDOWS_WARN_IGNORES_EXTEND = {
}

--非WINDOWS平台的BASE警告名，即-Wno-后面的部分
NWINDOWS_WARN_IGNORES = {
    "sign-compare",
    "unused-parameter",
    "unused-but-set-parameter",
    "unused-variable",
    "unused-but-set-variable",
    "unused-function",
    "deprecated",
}

--项目级追加的非WINDOWS警告名
NWINDOWS_WARN_IGNORES_EXTEND = {
}

--需要的FLAGS
BASE_FLAGS = {
}

--FLAGS
FLAGS = {

}

LINUX_FLAGS = {

}

DARWIN_FLAGS = {

}

GCC_FLAGS = {

}

CLANG_FLAGS = {

}

--需要的include目录
INCLUDES = {
}

--LINUX需要的include目录
LINUX_INCLUDES = {
}

--DARWIN需要的include目录
DARWIN_INCLUDES = {
}

--WINDOWS需要include目录
WINDOWS_INCLUDES = {
}

--目标文件前缀
--LIB_PREFIX = 1

--需要定义的选项
DEFINES = {
}

--DEVELOP(Develop配置)需要额外定义的选项
--仅对 Windows 的 Develop 配置生效（非 Windows 构建不使用该表）
DEVELOP_DEFINES = {
}

--RELEASE(Release配置)需要额外定义的选项
--Windows 的 Release 配置生效；非 Windows 构建（单配置，等同 release）也使用该表
RELEASE_DEFINES = {
}

--LINUX需要定义的选项
LINUX_DEFINES = {
}

--DARWIN需要定义的选项
DARWIN_DEFINES = {
}

--WINDOWS需要定义的选项
WINDOWS_DEFINES = {
}

--需要附加link库目录
LIBRARY_DIR = {
}

--WINDOWS需要附加link库目录
WINDOWS_LIBRARY_DIR = {
}

--LINUX需要附加link库目录
LINUX_LIBRARY_DIR = {
}

--DARWIN需要附加link库目录
DARWIN_LIBRARY_DIR = {
}

--源文件路径
SRC_DIRS = {
    "src"
}

--目标文件生成路径
--.so/.exe/.dll
DST_DIR = "bin"

--LIB文件生成路径
--.a/.lib
DST_LIB_DIR = "library"

--VS版本
MSVC_VERSION = 17
MSVC_TOOLSET = 143
MSVC_FMT_SLNX = false
MSVC_VERSION_FULL = "17.4.33103.184"

--是否开启C++异常处理
EXCEPTION_HANDLING = true

--VS工程是否开启多处理器编译(/MP)
MULTI_PROCESSOR_COMPILATION = true

--VS工程是否开启并行代码生成(/GL)
ENABLE_PARALLEL_CODE_GENERATION = true

--Windows编译配置，vcxproj/sln/slnx 三个模板共用
--OPTIMIZATION: Disabled/MinSpace/MaxSpeed/Full
--DIR: bin/library 下的输出子目录；DEBUG_INFO: 是否生成调试信息
SOLUTION_CONFIGS = {
    { NAME = "Develop", OPTIMIZATION = "Disabled", DIR = "develop", DEBUG_INFO = true },
    { NAME = "Release", OPTIMIZATION = "MaxSpeed",  DIR = "release", DEBUG_INFO = false },
}

--递归搜索子目录
RECURSION = true

--需要排除的源文件,目录基于$(SRC_DIR)
EXCLUDE_FILE = {
}

--需要连接的库文件
LIBS = {
}

--WINDOWS需要连接的库文件
--windows下没有-l自动连接的功能，库文件需要带前后缀
WINDOWS_LIBS = {
}

--LINUX需要连接的库文件
LINUX_LIBS = {
}

--DARWIN需要连接的库文件
DARWIN_LIBS = {
}

--LDFLAGS
LDFLAGS = {

}

LINUX_LDFLAGS = {

}

DARWIN_LDFLAGS = {

}


--WINDOWS预编译命令
--格式: { cmd, args }
--{ "copy /y", "bin/libcurl-x64.dll $(SolutionDir)bin" }
WINDOWS_PREBUILDS = {
}

--非WINDOWS预编译命令
--格式: cmd
--"cp -r bin/libcurl-x64.dll $(SolutionDir)bin"
NWINDOWS_PREBUILDS = {
}

--WINDOWS编译后命令
--格式: { cmd, args }
--{ "copy /y", "bin/libcurl-x64.dll $(SolutionDir)bin" }
WINDOWS_POSTBUILDS = {
}

--非WINDOWS编译后命令
--格式: cmd
--"cp -r bin/libcurl-x64.dll $(SolutionDir)bin"
NWINDOWS_POSTBUILDS = {
}

--目标文件，可以在这里定义，如果没有定义，share.mak会自动生成
OBJS = {
}

--依赖项目
DEPS = {
}

--分组定义
GROUP = "proj"
