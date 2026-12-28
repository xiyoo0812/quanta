#pragma once
#include <map>

#include "lua_kit.h"

#include "url.h"
#include "http.h"
#include "http2.h"
#include "websocket.h"

namespace luabus {
    inline thread_local luabuf lcbuf;

    inline luabuf* get_buff() {
        return &lcbuf;
    }

    inline codec_base* wss_codec(codec_base* codec, bool mask) {
        wsscodec* wcodec = new wsscodec();
        wcodec->set_codec(codec);
        wcodec->set_buff(get_buff());
        if (mask) wcodec->build_mask();
        return wcodec;
    }

    inline codec_base* httpd_codec() {
        httpcodec* hcodec = new httpdcodec();
        hcodec->set_buff(get_buff());
        return hcodec;
    }

    inline codec_base* httpc_codec() {
        httpcodec* hcodec = new httpccodec();
        hcodec->set_buff(get_buff());
        return hcodec;
    }

    inline codec_base* http2c_codec() {
        auto hcodec = new http2codec<h2c_stream>();
        hcodec->set_buff(get_buff());
        return hcodec;
    }

    inline codec_base* grpcc_codec() {
        auto hcodec = new http2codec<grpcc_stream>();
        hcodec->set_buff(get_buff());
        return hcodec;
    }

    inline codec_base* http2d_codec() {
        auto hcodec = new http2codec<h2d_stream>();
        hcodec->set_buff(get_buff());
        return hcodec;
    }

    inline void set_content_codec(codec_base* base, string_view type, codec_base* content_type, codec_base* content_encoding) {
        http_codec_base* hcodec = dynamic_cast<http_codec_base*>(base);
        if (hcodec) {
            hcodec->set_content_encoding_codec(content_encoding);
            hcodec->set_content_type_codec(type, content_type);
        }
    }
}
