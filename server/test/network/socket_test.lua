-- socket_test.lua
local json        = require("ljson")
local jsoncodec   = json.jsoncodec
local log_info    = logger.info

local thread_mgr  = quanta.get("thread_mgr")

local PORT        = 28500
local ROUNDS      = 5
local MAX_RETRY   = 3         --全量并发下连接可能被拥塞打断, 允许整体重试

local TestCase    = import("test/case.lua")
local Socket      = import("driver/socket.lua")
local SocketTest  = class(TestCase)

--handler 用普通 table(每个文件只允许一个 class, 这里不再用 class())
local function make_handler(name, server, on_result)
    local obj = { codec = jsoncodec(), server = server, name = name }
    function obj:on_socket_accept(socket, token)
        socket:set_codec(self.codec)
    end
    function obj:on_socket_recv(socket, data)
        if self.server then
            --服务端收到: 回一条固定消息
            socket:send_data({ msg = "pong-from-server", index = data.index or 0 })
        else
            --客户端收到回复
            on_result(data)
        end
    end
    function obj:on_socket_error(socket, token, err)
        log_info("[socket][{}] error: {}, {}", self.name, token, err)
    end
    return obj
end

--单轮往返: server listen -> client connect -> 串行 N 次 ping/pong -> 关闭
--返回 recv_count, client_recvs
local function one_round(self)
    local client_recvs = {}    --按 index 存(可能乱序 => 稀疏表)
    local recv_count = 0
    local client_sock = nil
    local server_sock = nil
    local server_done = false
    local listen_ok, listen_err = false, nil
    local connect_ok, connect_err = false, nil

    --server: listen + 收消息回包; 用 fork 让其存活, 但要等它就绪
    local server_ready = false
    thread_mgr:fork(function()
        server_sock = Socket(make_handler("socket-svr", true, nil))
        local ok, err = server_sock:listen("127.0.0.1", PORT)
        listen_ok, listen_err = ok, err
        if not ok then
            server_ready = true
            return
        end
        server_sock:set_codec(jsoncodec())   --listener 继承 codec, accept 连接自动带上
        server_ready = true
        while not server_done do
            thread_mgr:sleep(50)
        end
    end)

    --等 server listen 就绪
    local ready_deadline = quanta.clock_ms + 10000
    while not server_ready and quanta.clock_ms < ready_deadline do
        thread_mgr:sleep(50)
    end

    --client: connect + 串行发 ROUNDS 次, 每次等回复
    client_sock = Socket(make_handler("socket-cli", false, function(data)
        if data and data.index and not client_recvs[data.index] then
            client_recvs[data.index] = data
            recv_count = recv_count + 1
        end
    end))
    local ok, err = client_sock:connect("127.0.0.1", PORT)
    connect_ok, connect_err = ok, err
    if ok then
        client_sock:set_codec(jsoncodec())
        --等服务端 accept 的 fork 回调完成 codec 初始化
        thread_mgr:sleep(200)
        for i = 1, ROUNDS do
            client_sock:send_data({ msg = "ping-from-client", index = i })
            for _ = 1, 30 do
                if client_recvs[i] then break end
                thread_mgr:sleep(50)
            end
        end
    end

    --收尾
    server_done = true
    thread_mgr:sleep(50)
    if client_sock then client_sock:close() end
    if server_sock then server_sock:close() end
    return recv_count, client_recvs, listen_ok, listen_err, connect_ok, connect_err
end

function SocketTest:run()
    local recv_count, client_recvs = 0, {}
    local listen_ok, listen_err, connect_ok, connect_err
    --全量并发下首轮连接可能被拥塞打断, 失败则整体重试
    for attempt = 1, MAX_RETRY do
        recv_count, client_recvs, listen_ok, listen_err, connect_ok, connect_err = one_round(self)
        if recv_count == ROUNDS then
            break
        end
        log_info("[socket] round {} failed (recv={}), retry {}",
            attempt, recv_count, attempt < MAX_RETRY and attempt + 1 or "last")
        thread_mgr:sleep(300)
    end

    self:report("socket server listen", listen_ok == true, listen_err, "ok")
    self:report("socket client connect", connect_ok == true, connect_err, "ok")
    self:report("socket rounds count", recv_count == ROUNDS, recv_count, ROUNDS)
    local all_ok = true
    for i = 1, ROUNDS do
        if not client_recvs[i] or client_recvs[i].msg ~= "pong-from-server" or client_recvs[i].index ~= i then
            all_ok = false
        end
    end
    self:report("socket all rounds matched", all_ok, all_ok, true)
    log_info("[socket] final rounds={}", recv_count)
end

return SocketTest
