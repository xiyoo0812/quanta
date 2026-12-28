--socketls.lua
local tls           = require("luatls")

local Socket        = import("driver/socket.lua")

local log_info      = logger.info
local stlscodec     = tls.tlscodec
local lnext_id      = luakit.next_id
local httpccodec    = luabus.httpccodec
local content_codec = luabus.set_content_codec

local thread_mgr    = quanta.get("thread_mgr")

local TIMEOUT       = quanta.enum("NetwkTime", "CONNECT_TIMEOUT")
local HTTP_TIMEOUT  = quanta.enum("NetwkTime", "HTTP_CALL_TIMEOUT")

local CAFILE        = "./data/cacert.pem"

local Socketls = class(Socket)
local prop = property(Socketls)
prop:reader("tls_handshake", false) --handshake
prop:reader("alpn_protos", nil)     --alpn_protos
prop:reader("tls_codec", nil)       --tls_codec
prop:reader("host_name", nil)       --host_name
prop:accessor("tls_enable", true)   --tls_enable

function Socketls:__init(host, ip, port)
end

function Socketls:close()
    self.tls_handshake = false
    Socket.close(self)
end

function Socketls:__static()
    tls.init_cas(CAFILE)
end

function Socketls:set_codec(codec)
    if self.codec then
        self.codec:set_codec(codec)
        self.tls_codec = codec
    else
        Socket.set_codec(self, codec)
    end
end

function Socketls:set_content_codec(content, codec)
    content_codec(self.tls_codec or self.codec, content, codec)
end

function Socketls:is_ready()
    return self.tls_handshake
end

function Socketls:on_tls_handshake(codec)
    if codec:isfinish() then
        self.tls_handshake = true
        codec.tls_handshaked()
    else
        self:send_data()
    end
end

function Socketls:on_tls_handshaked()
    self:set_codec(httpccodec())
    return true
end

function Socketls:on_socket_connected()
    self.alive = true
    if self.tls_enable then
        local tlscodec = stlscodec(self.host_name, self.alpn_protos)
        local handshake_id = lnext_id()
        tlscodec.tls_handshaked = function()
            thread_mgr:response(handshake_id, true)
        end
        self:set_codec(tlscodec)
        self:send_data()
        local ok, res = thread_mgr:yield(handshake_id, self.ip, TIMEOUT)
        if not ok then
            self:close()
            return ok, res
        end
    else
        self.tls_handshake = true
    end
    log_info("[Socketls][on_socket_connected] tls handshake success!")
    return self:on_tls_handshaked()
end

function Socketls:on_socket_error(token, err)
    self.tls_handshake = false
    Socket.on_socket_error(self, token, err)
end

function Socketls:on_socket_recv(...)
    if self.tls_handshake then
        return self:on_http_recv(...)
    end
    self:on_tls_handshake(...)
end

function Socketls:on_http_recv(session_id, status, headers, body)
    thread_mgr:response(session_id, true, status, body, headers)
end

function Socketls:send_packet(url, ...)
    if self.tls_handshake then
        local session_id = lnext_id()
        local send_len = self.session:call_text(session_id, url, ...)
        if send_len <= 0 then
            return false, "send data failed"
        end
        return thread_mgr:yield(session_id, url, HTTP_TIMEOUT)
    end
    return false, "socket not handshake"
end

return Socketls
