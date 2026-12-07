--region_cfg.lua
--source: region.xlsm
--luacheck: ignore 631

--获取配置表
local config_mgr = quanta.get("config_mgr")
local region = config_mgr:get_table("region")

--导出配置字段
region:upsert_field("name", "string")
region:upsert_field("region", "int")
region:upsert_field("status", "int")

--导出配置内容
region:upsert({
    name='傲世天下',
    region=1,
    status=1
})

region:upsert({
    name='龙腾四海',
    region=2,
    status=1
})

region:upsert({
    name='风云再起',
    region=3,
    status=1
})

region:update()
