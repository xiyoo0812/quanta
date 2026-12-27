#工程名字
PROJECT_NAME = luazip

#目标名字
TARGET_NAME = luazip

#系统环境
UNAME_S = $(shell uname -s)

#编译器
ifneq (,$(findstring clang++, $(CXX)))
    COMPILER := clang
else ifneq (,$(findstring g++, $(CXX)))
    COMPILER := gcc
else
    COMPILER := unknown
endif

$(info ==============================================)
$(info PROJECT: $(PROJECT_NAME))
$(info OS: $(UNAME_S) Compiler: $(COMPILER) ($(CXX)))
$(info ==============================================)

#伪目标
.PHONY: clean all target pre_build post_build
all : pre_build target post_build

#CFLAG
MYCFLAGS =

#需要定义的FLAG
MYCFLAGS += -Wno-sign-compare
MYCFLAGS += -Wno-unused-parameter
MYCFLAGS += -Wno-unused-but-set-parameter
MYCFLAGS += -Wno-unused-variable
MYCFLAGS += -Wno-unused-but-set-variable
MYCFLAGS += -Wno-unused-function
MYCFLAGS += -Wno-deprecated
MYCFLAGS += -Wno-narrowing

#c标准库版本
#gnu99/gnu11/gnu17
STDC = -std=gnu99

#c++标准库版本
#c++11/c++14/c++17/c++20/c++23
STDCPP = -std=c++20

#需要的include目录
MYCFLAGS += -I../../extend/lua/lua
MYCFLAGS += -I../../extend/luakit/include

#需要定义的选项
MYCFLAGS += -DMINIZ_NO_STDIO
MYCFLAGS += -DMINIZ_NO_TIME
MYCFLAGS += -DMINIZ_NO_ARCHIVE_WRITING_APIS
MYCFLAGS += -D__EMSCRIPTEN__
ifeq ($(UNAME_S), Linux)
MYCFLAGS += -D_LARGEFILE64_SOURCE
MYCFLAGS += -DHAVE_CONFIG_H
endif
ifeq ($(UNAME_S), Darwin)
MYCFLAGS += -D_LARGEFILE64_SOURCE
MYCFLAGS += -DHAVE_CONFIG_H
endif

#LDFLAGS
LDFLAGS =


#需要连接的库文件
LIBS =
#自定义库
LIBS += -llua
#系统库
LIBS += -lm -ldl -lstdc++ -lpthread

#定义基础的编译选项
ifndef CC
CC = gcc
endif
ifndef CX
CX = c++
endif
CFLAGS = -g -O2 -Wall -fexceptions $(STDC) $(MYCFLAGS)
CXXFLAGS = -g -O2 -Wall -fexceptions $(STDCPP) $(MYCFLAGS)

#项目目录
ifndef SOLUTION_DIR
SOLUTION_DIR=./
endif

#临时文件目录
INT_ROOT = $(SOLUTION_DIR)temp/$(PROJECT_NAME)
INT_DIR = $(INT_ROOT)/x-nix

#输出目录（linux/macos/android 等类 unix 平台统一放到 bin/x-nix 与 library/x-nix）
BIN_DIR = $(SOLUTION_DIR)bin/x-nix
LIB_DIR = $(SOLUTION_DIR)library/x-nix

#目标文件前缀，定义则.so和.a加lib前缀，否则不加
PROJECT_PREFIX =

#目标定义
MYCFLAGS += -fPIC
TARGET_DIR = $(BIN_DIR)
TARGET_DYNAMIC =  $(TARGET_DIR)/$(PROJECT_PREFIX)$(TARGET_NAME).so
#soname
ifeq ($(UNAME_S), Linux)
LDFLAGS += -Wl,-soname,$(PROJECT_PREFIX)$(TARGET_NAME).so
endif
#install_name
ifeq ($(UNAME_S), Darwin)
LDFLAGS += -Wl,-install_name,$(PROJECT_PREFIX)$(TARGET_NAME).so
endif

#link添加.so目录
LDFLAGS += -L$(BIN_DIR)
LDFLAGS += -L$(LIB_DIR)

#自动生成目标
SOURCES =
SOURCES += src/luazip.cpp
SOURCES += src/lz4/lz4.c
SOURCES += src/miniz/miniz.c
SOURCES += src/snappy/snappy-sinksource.cc
SOURCES += src/snappy/snappy-stubs-internal.cc
SOURCES += src/snappy/snappy.cc
SOURCES += src/zstd/zstd.c

CSOURCES = $(patsubst %.c, $(INT_DIR)/%.o, $(SOURCES))
MSOURCES = $(patsubst %.m, $(INT_DIR)/%.o, $(CSOURCES))
CCSOURCES = $(patsubst %.cc, $(INT_DIR)/%.o, $(MSOURCES))
OBJS = $(patsubst %.cpp, $(INT_DIR)/%.o, $(CCSOURCES))

# 编译所有源文件
$(INT_DIR)/%.o : %.c
	$(CC) $(CFLAGS) -c $< -o $@
$(INT_DIR)/%.o : %.m
	$(CC) $(CFLAGS) -c $< -o $@
$(INT_DIR)/%.o : %.cc
	$(CX) $(CXXFLAGS) -c $< -o $@
$(INT_DIR)/%.o : %.cpp
	$(CX) $(CXXFLAGS) -c $< -o $@

$(TARGET_DYNAMIC) : $(OBJS)
	$(CC) -o $@ -shared $(OBJS) $(LDFLAGS) $(LIBS)

#target伪目标
target : $(TARGET_DYNAMIC)

#clean伪目标
clean :
	rm -rf $(INT_ROOT)

#预编译
pre_build:
	mkdir -p $(INT_DIR)
	mkdir -p $(TARGET_DIR)
	mkdir -p $(BIN_DIR)
	mkdir -p $(LIB_DIR)
	mkdir -p $(INT_DIR)/src
	mkdir -p $(INT_DIR)/src/lz4
	mkdir -p $(INT_DIR)/src/miniz
	mkdir -p $(INT_DIR)/src/snappy
	mkdir -p $(INT_DIR)/src/zstd

#后编译
post_build:
