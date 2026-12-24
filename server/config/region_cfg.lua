--region_cfg.lua
--source: region.xlsm
--luacheck: ignore 631

--获取配置表
local config_mgr = quanta.get("config_mgr")
local region = config_mgr:get_table("region")

--导出配置字段
region:upsert_field("advise", "bool")
region:upsert_field("mode", "int")
region:upsert_field("name", "string")
region:upsert_field("region", "int")
region:upsert_field("status", "int")

--导出配置内容
region:upsert({
    advise=false,
    mode=1,
    name='傲世天下',
    region=1,
    status=3
})

region:upsert({
    advise=false,
    mode=1,
    name='龙腾四海',
    region=2,
    status=4
})

region:upsert({
    advise=true,
    mode=1,
    name='风云再起',
    region=3,
    status=1
})

region:upsert({
    advise=true,
    mode=1,
    name='风云变幻',
    region=4,
    status=2
})

region:update()
