--quanta
import("kernel.lua")

quanta.startup(function()
    --注册中心(接收各节点注册、维护节点列表)
    import("center/center_registry.lua")
    --中心管理(GM分发 + 运维HTTP接口)
    import("center/center_mgr.lua")
    --指标汇总(中心化采集: 汇总各节点上报的指标并统一输出)
    import("center/metric_mgr.lua")
    --在线数据汇总(DAU 二级缓存 + CCU 汇总 + 持久化)
    import("center/dau_mgr.lua")
    --集群GM分发
    import("center/gm_cluster.lua")
    --协议过滤器与本地GM
    import("center/center_gm.lua")
end)
