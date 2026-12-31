--dau_store_test.lua
--DAU 文件持久化用例：明细追加/读取、计数写入/读取、过期归档清理、路径命名

local log_info      = logger.info

local TestCase      = import("test/case.lua")
local DauStoreTest  = class(TestCase)

function DauStoreTest:setup()
    self:prepare_temp()
end

function DauStoreTest:run()
    local DauStore = import("center/dau_store.lua")

    local dir = self:temp_path()
    local store = DauStore(dir)

    ------------------------------------------------------------------
    --1. 文件命名
    ------------------------------------------------------------------
    local user_file = store:user_file(2026001)
    self:check_true("user file name", user_file:find("dau.2026001.txt", 1, true) ~= nil, user_file)
    local count_file = store:count_file(2026001)
    self:check_true("count file name", count_file:find("dau.2026001.cnt", 1, true) ~= nil, count_file)

    ------------------------------------------------------------------
    --2. 目录自动创建
    ------------------------------------------------------------------
    local sub_dir = self:temp_path("dau_dir")
    local sub_store = DauStore(sub_dir)
    self:check_true("mkdir dir", sub_store:ensure_dir())
    self:check_true("dir exists", stdfs.exists(sub_dir))

    ------------------------------------------------------------------
    --3. 明细追加与读取
    ------------------------------------------------------------------
    self:check_true("append users", store:append_users(2026001, { "u1", "u2" }))
    local users = store:load_users(2026001)
    self:check_equal("load users size", #users, 2)
    self:check_equal("load users first", users[1], "u1")
    self:check_equal("load users second", users[2], "u2")
    --追加为空集合时直接返回, 不产生文件
    self:check_true("append empty", store:append_users(2026002, {}))
    self:check_equal("load missing day", #store:load_users(2026002), 0)
    --重复追加允许重复落盘(去重由上层集合负责)
    self:check_true("append again", store:append_users(2026001, { "u1" }))
    self:check_equal("load users repeat", #store:load_users(2026001), 3)

    ------------------------------------------------------------------
    --4. 计数写入与读取
    ------------------------------------------------------------------
    self:check_true("save count", store:save_count(2026001, 42))
    self:check_equal("load count", store:load_count(2026001), 42)
    self:check_equal("load count missing", store:load_count(2026999), nil)

    ------------------------------------------------------------------
    --5. 过期归档清理
    ------------------------------------------------------------------
    --旧文件(超出保留天数)应被清理, 新文件保留
    store:append_users(2026001, { "old1" })
    store:save_count(2026001, 1)
    store:append_users(2026090, { "new1" })
    store:save_count(2026090, 1)
    local removed = store:cleanup(30, 2026100)
    self:check_equal("cleanup removed", removed, 1)
    self:check_equal("old file cleaned", #store:load_users(2026001), 0)
    self:check_equal("new file kept", #store:load_users(2026090), 1)
    self:check_equal("new count kept", store:load_count(2026090), 1)

    log_info("[dau_store] done: append/load, count, cleanup")
end

function DauStoreTest:on_cleanup()
    self:cleanup_temp()
end

return DauStoreTest
