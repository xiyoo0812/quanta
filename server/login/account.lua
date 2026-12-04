--account.lua

local tinsert       = table.insert
local log_debug     = logger.debug
local guid_new      = codec.guid_new

local store_mgr     = quanta.get("store_mgr")

local Account = class()
local prop = property(Account)
prop:reader("open_id", "")          --open_id
prop:reader("region_players", {})   --region_players
prop:accessor("region", 0)            --region

local store = storage(Account, "account")
store:store_value("token", 0)       --token
store:store_value("lobby", 0)       --lobby
store:store_value("user_id", 0)     --user_id
store:store_value("device_id", 0)   --device_id
store:store_value("create_time", 0) --create_time
store:store_value("channel","")     --channel
store:store_values("params", {})    --params
store:store_values("players", {})   --players

function Account:__init(open_id)
    self.open_id = open_id
end

function Account:create(token, device_id, params, channel)
    self.token = token
    self.params = params
    self.device_id = device_id
    self.create_time = quanta.now
    self.channel = channel or "default"
    self.user_id = guid_new(quanta.service, quanta.index)
    self:flush_account_db(true)
    return true
end

function Account:is_newbee()
    return self.create_time == 0
end

function Account:update_params(params)
    for key, value in pairs(params) do
        self:save_params_field(key, value)
    end
end

function Account:get_player(player_id)
    return self.players[player_id]
end

function Account:get_player_count()
    return self.region_players[self.region] or 0
end

function Account:load()
    return store_mgr:load(self, self.open_id, "account")
end

function Account:on_db_account_load(data)
    log_debug("[Account][on_db_account_load] data:{}", data)
    if data.open_id then
        self:set_token(data.token)
        self:set_lobby(data.lobby)
        self:set_params(data.params)
        self:set_user_id(data.user_id)
        self:set_device_id(data.device_id)
        self:set_create_time(data.create_time)
        self:set_channel(data.channel or "default")
        self:set_players(data.players)
    end
    for _, player in pairs(self.players or {}) do
        self:update_player_count(player.region, 1)
    end
end

function Account:update_player_count(region, delta)
    local count = self.region_players[region] or 0
    self.region_players[region] = count + delta
end

function Account:add_player(player_id, player_data)
    self:update_player_count(player_data.region, 1)
    self:save_players_field(player_id, player_data)
    self:flush_account_db(true)
end

function Account:del_player(player_id)
    local player_data = self.players[player_id]
    if player_data then
        self:update_player_count(player_data.region, -1)
        self:del_players_field(player_id)
        self:flush_account_db(true)
        return true
    end
    return false
end

function Account:pack2client(response)
    local players = {}
    for player_id, player_data in pairs(self.players) do
        tinsert(players, player_data)
    end
    response.players = players
    response.region = self.region
    response.user_id = self.user_id
end

return Account
