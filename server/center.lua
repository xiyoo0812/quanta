--quanta
import("kernel.lua")

quanta.startup(function()
    --注册中心(接收各节点注册、维护节点列表)
    import("center/center_registry.lua")
    --中心管理(GM分发 + 运维HTTP接口)
    import("center/center_mgr.lua")
    --集群GM分发
    import("center/gm_cluster.lua")
    --协议过滤器与本地GM
    import("center/center_gm.lua")
end)
