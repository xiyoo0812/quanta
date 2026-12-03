--region_cfg.lua
--source: region.xlsm
--luacheck: ignore 631

--获取配置表
local config_mgr = quanta.get("config_mgr")
local region = config_mgr:get_table("region")

--导出配置字段
region:upsert_field("enable", "bool")
region:upsert_field("id", "int")
region:upsert_field("name", "string")
region:upsert_field("status", "int")

--导出配置内容
region:upsert({
    enable=true,
    id=1,
    name='服务器1',
    status=0
})

region:upsert({
    enable=true,
    id=2,
    name='服务器2',
    status=0
})

region:upsert({
    enable=true,
    id=3,
    name='服务器3',
    status=0
})

region:update()
