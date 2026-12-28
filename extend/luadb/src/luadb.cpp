#define LUA_LIB

#include "luadb.h"

namespace luadb {

    thread_local bson tbson;
    thread_local luabuf lbbuf;

    static codec_base* rds_codec(codec_base* codec) {
        rdscodec* rcodec = new rdscodec();
        rcodec->set_codec(codec);
        rcodec->set_buff(get_buff());
        return rcodec;
    }

    static codec_base* mysql_codec(size_t session_id) {
        mysqlscodec* codec = new mysqlscodec(session_id);
        codec->set_buff(get_buff());
        return codec;
    }

    static codec_base* pgsql_codec() {
        pgsqlscodec* codec = new pgsqlscodec();
        codec->set_buff(get_buff());
        return codec;
    }

    static int encode(lua_State* L) {
        return tbson.encode(L);
    }

    static int decode(lua_State* L) {
        return tbson.decode(L);
    }

    static int pairs(lua_State* L) {
        return tbson.pairs(L);
    }

    static int regex(lua_State* L) {
        return tbson.regex(L);
    }

    static int binary(lua_State* L) {
        return tbson.binary(L);
    }

    static int objectid(lua_State* L) {
        return tbson.objectid(L);
    }

    static int int64(lua_State* L, int64_t value) {
        return tbson.int64(L, value);
    }

    static int date(lua_State* L, int64_t value) {
        return tbson.date(L, value * 1000);
    }

    static void init_static_bson() {
        for (uint32_t i = 0; i < max_bson_index; ++i) {
            bson_numstr_len[i] = std::format_to_n(bson_numstrs[i], 4, "{}", i).size;
        }
    }

    static codec_base* mongo_codec(lua_State* L) {
        mgocodec* codec = new mgocodec();
        codec->set_buff(&lbbuf);
        codec->set_bson(&tbson);
        return codec;
    }

    int open_luadb(lua_State* L) {
        luakit::kit_state kit_state(L);
        tbson.set_buff(&lbbuf);
        auto lluadb = kit_state.new_table();
        lluadb.set_function("mysqlcodec", mysql_codec);
        lluadb.set_function("pgsqlcodec", pgsql_codec);
        lluadb.set_function("rediscodec", rds_codec);
        lluadb.set_function("mongocodec", mongo_codec);
        lluadb.set_function("objectid", objectid);
        lluadb.set_function("encode", encode);
        lluadb.set_function("decode", decode);
        lluadb.set_function("binary", binary);
        lluadb.set_function("int64", int64);
        lluadb.set_function("pairs", pairs);
        lluadb.set_function("regex", regex);
        lluadb.set_function("date", date);
        lluadb.new_enum("pgsql_type_f",
            "BIND", BIND,
            "SYNC", SYNC,
            "CLOSE", CLOSE,
            "QUERY", QUERY,
            "PARSE", PARSE,
            "FLUSH", FLUSH,
            "EXECUTE", EXECUTE,
            "DISCRIBE", DISCRIBE,
            "PASSWORD", PASSWORD,
            "FUNC_CALL", FUNC_CALL,
            "STARTUP", STARTUP
        );
        lluadb.new_enum("auth_type_t",
            "OK", OK,
            "V5", V5,
            "MD5", MD5,
            "SCM", SCM,
            "GSS", GSS,
            "SSPI", SSPI,
            "SASL", SASL,
            "CLEARTEXT", CLEARTEXT,
            "SASL_FINAL", SASL_FINAL,
            "GSS_CONTINUE", GSS_CONTINUE,
            "SASL_CONTINUE", SASL_CONTINUE
        );
        lluadb.new_enum("BSON_TYPE",
            "BSON_EOO", BSON_EOO,
            "BSON_REAL", BSON_REAL,
            "BSON_STRING", BSON_STRING,
            "BSON_DOCUMENT", BSON_DOCUMENT,
            "BSON_ARRAY", BSON_ARRAY,
            "BSON_BINARY", BSON_BINARY,
            "BSON_OBJECTID", BSON_OBJECTID,
            "BSON_BOOLEAN", BSON_BOOLEAN,
            "BSON_DATE", BSON_DATE,
            "BSON_NULL", BSON_NULL,
            "BSON_REGEX", BSON_REGEX,
            "BSON_JSCODE", BSON_JSCODE,
            "BSON_INT32", BSON_INT32,
            "BSON_INT64", BSON_INT64,
            "BSON_INT128", BSON_INT128,
            "BSON_MINKEY", BSON_MINKEY,
            "BSON_MAXKEY", BSON_MAXKEY
        );
        return kit_state.register_lib("luadb", lluadb);
    }
}

extern "C" {
    LUALIB_API int luaopen_luadb(lua_State* L) {
        luadb::init_static_bson();
        return luadb::open_luadb(L);
    }
}
