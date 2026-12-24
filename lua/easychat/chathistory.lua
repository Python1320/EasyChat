if SERVER then AddCSLuaFile() return end

local EasyChat = _G.EasyChat or {}
_G.EasyChat = EasyChat

local ChatHistory = {}
EasyChat.ChatHistory = ChatHistory

local EC_HISTORY_MAX = CreateConVar("easychat_history_max", "200", FCVAR_ARCHIVE, "Max history messages per channel")
local function max_messages() return math.max(1, EC_HISTORY_MAX:GetInt()) end

local MAX_SQL_ERRORS = 5
local PRUNE_INTERVAL = 20

-- false when sqlite is unusable: everything below then does nothing, so the chat keeps working
ChatHistory.Available = true

local sql_error_count = 0
local function query(sql_str, ...)
	if not ChatHistory.Available then return false end

	if select("#", ...) > 0 then sql_str = sql_str:format(...) end

	local res = sql.Query(sql_str)
	if res ~= false then return true, res or {} end

	local msg = tostring(sql.LastError())
	sql_error_count = sql_error_count + 1

	if hook.Run("ECSQLiteErrored", msg) ~= true then
		ErrorNoHalt(("[EasyChat] SQL error: %s\n  Query: %s\n"):format(msg, sql_str))
	end

	if sql_error_count >= MAX_SQL_ERRORS then
		ChatHistory.Available = false
		print("[EasyChat] Too many SQL errors, chat history is disabled until you rejoin")
	end

	return false
end

local CHANNEL_NAMES = {}
local CHANNEL_IDS = {}

local function setup()
	if not query([[CREATE TABLE IF NOT EXISTS ec_channels (
		id INTEGER PRIMARY KEY AUTOINCREMENT,
		name TEXT NOT NULL UNIQUE
	)]]) then return false end

	if not query([[CREATE TABLE IF NOT EXISTS ec_history (
		id INTEGER PRIMARY KEY AUTOINCREMENT,
		channel_id INTEGER NOT NULL,
		data TEXT NOT NULL,
		created_at INTEGER NOT NULL
	)]]) then return false end

	query("CREATE INDEX IF NOT EXISTS idx_ec_history_channel ON ec_history(channel_id)")

	local ok, rows = query("SELECT id, name FROM ec_channels")
	if not ok then return false end

	for _, row in ipairs(rows) do
		local id = tonumber(row.id)
		CHANNEL_IDS[row.name] = id
		CHANNEL_NAMES[id] = row.name
	end

	return true
end

if not setup() then ChatHistory.Available = false end

-- Segment format:
--   { t = "c", r, g, b, a }    -- color
--   { t = "s", v = "text" }    -- string
--   { t = "p", s = "sid64", n = "nick" } -- player (stored by SteamID64)

local function ensure_channel_id(name)
	name = tostring(name)
	if CHANNEL_IDS[name] then return CHANNEL_IDS[name] end

	query("INSERT OR IGNORE INTO ec_channels (name) VALUES (%s)", sql.SQLStr(name))

	local ok, rows = query("SELECT id FROM ec_channels WHERE name = %s", sql.SQLStr(name))
	if not ok or not rows[1] then return nil end

	local id = tonumber(rows[1].id)
	CHANNEL_IDS[name] = id
	CHANNEL_NAMES[id] = name
	return id
end

local saves_until_prune = {}
function ChatHistory.Save(channel, segments)
	if not channel or not segments or #segments == 0 then return end

	local json = util.TableToJSON(segments)
	if not json then return end

	local cid = ensure_channel_id(channel)
	if not cid then return end

	if not query(
		"INSERT INTO ec_history (channel_id, data, created_at) VALUES (%d, %s, %d)",
		cid, sql.SQLStr(json), os.time()
	) then return end

	-- Get() never returns more than the maximum, so the extra rows can wait a bit
	local remaining = saves_until_prune[cid] or 0
	if remaining > 0 then
		saves_until_prune[cid] = remaining - 1
		return
	end

	saves_until_prune[cid] = PRUNE_INTERVAL
	query(
		[[DELETE FROM ec_history WHERE channel_id = %d AND id <= (
			SELECT id FROM ec_history WHERE channel_id = %d ORDER BY id DESC LIMIT 1 OFFSET %d
		)]],
		cid, cid, max_messages()
	)
end

-- returns the newest messages, oldest first
function ChatHistory.Get(channel, limit)
	local cid = CHANNEL_IDS[tostring(channel)]
	if not cid then return {} end

	local ok, rows = query(
		"SELECT id, data, created_at FROM ec_history WHERE channel_id = %d ORDER BY id DESC LIMIT %d",
		cid, limit or max_messages()
	)
	if not ok then return {} end

	local result = {}
	for i = #rows, 1, -1 do
		local row = rows[i]
		local segments = util.JSONToTable(row.data)
		if segments then
			table.insert(result, {
				id = tonumber(row.id),
				segments = segments,
				timestamp = tonumber(row.created_at)
			})
		end
	end
	return result
end

function ChatHistory.Clear(channel)
	if not channel then
		query("DELETE FROM ec_history")
		return
	end

	local cid = CHANNEL_IDS[tostring(channel)]
	if cid then query("DELETE FROM ec_history WHERE channel_id = %d", cid) end
end

function ChatHistory.GetChannels()
	local ok, rows = query("SELECT DISTINCT channel_id FROM ec_history ORDER BY channel_id")
	if not ok then return {} end

	local channels = {}
	for _, row in ipairs(rows) do
		table.insert(channels, CHANNEL_NAMES[tonumber(row.channel_id)])
	end
	return channels
end

function ChatHistory.Count(channel)
	local cid = CHANNEL_IDS[tostring(channel)]
	if not cid then return 0 end

	local ok, rows = query("SELECT COUNT(*) AS cnt FROM ec_history WHERE channel_id = %d", cid)
	return ok and rows[1] and tonumber(rows[1].cnt) or 0
end

function ChatHistory.Replay(channel, richtext)
	local history = ChatHistory.Get(channel)
	for _, entry in ipairs(history) do
		for _, seg in ipairs(entry.segments) do
			if seg.t == "c" then
				richtext:InsertColorChange(seg.r, seg.g, seg.b, seg.a or 255)
			elseif seg.t == "s" then
				richtext:AppendText(seg.v)
			elseif seg.t == "p" then
				local ply = seg.s and player.GetBySteamID64 and player.GetBySteamID64(seg.s)
				if IsValid(ply) then
					local tc = team.GetColor(ply:Team())
					richtext:InsertColorChange(tc.r, tc.g, tc.b, tc.a)
					richtext:AppendText(ply:Nick())
				else
					richtext:AppendText(seg.n or "[Offline Player]")
				end
			end
		end
	end
	if #history > 0 then
		local last_ts = history[#history].timestamp
		local ts = last_ts and last_ts > 1000000000 and os.date("%Y-%m-%d %H:%M", last_ts) or "????-??-?? ??:??"

		richtext:InsertColorChange(80, 80, 80, 255)
		richtext:AppendText("\n______________________________________\n")
		richtext:InsertColorChange(80, 160, 255, 255)
		richtext:AppendText("    ")
		richtext:AppendText(language.GetPhrase("chat"))
		richtext:AppendText(" ")
		richtext:AppendText(language.GetPhrase("history"))
		richtext:AppendText(": ")
		richtext:AppendText(ts)
		richtext:AppendText("\n")
		richtext:InsertColorChange(80, 80, 80, 255)
		richtext:AppendText("______________________________________\n\n")

		local text_color = EasyChat.UseDermaSkin and richtext:GetSkin().text_normal or color_white
		richtext:InsertColorChange(text_color.r, text_color.g, text_color.b, text_color.a)
	end
end

-- plain text versions of the above, for modules written against the old text file history
function EasyChat.SaveToHistory(name, content)
	if not name or not content or content == "" then return end
	ChatHistory.Save(name, { { t = "s", v = content } })
end

function EasyChat.ReadFromHistory(name)
	if not name then return "" end

	local text = {}
	for _, entry in ipairs(ChatHistory.Get(name)) do
		for _, seg in ipairs(entry.segments) do
			table.insert(text, seg.v or seg.n)
		end
	end
	return table.concat(text)
end

concommand.Add("easychat_history_clear", function()
	ChatHistory.Clear()
	print("[EasyChat History] All history cleared")
end)

concommand.Add("easychat_history_debug", function()
	if not ChatHistory.Available then
		print("[EasyChat History] SQLite not available")
		return
	end

	local channels = ChatHistory.GetChannels()
	if #channels == 0 then
		print("[EasyChat History] No history found")
		return
	end

	print("[EasyChat History] Channels: " .. #channels)
	for _, ch in ipairs(channels) do
		local entries = ChatHistory.Get(ch, 500)
		print(string.format("  [%s] %d entries", ch, #entries))
		for _, e in ipairs(entries) do
			local time_str = os.date("%Y-%m-%d %H:%M:%S", e.timestamp)
			local seg_summary = {}
			for _, seg in ipairs(e.segments) do
				if seg.t == "c" then
					table.insert(seg_summary, string.format("Color(%d,%d,%d)", seg.r, seg.g, seg.b))
				elseif seg.t == "s" then
					local v = seg.v:gsub("\n", "\\n"):sub(1, 60)
					table.insert(seg_summary, string.format("%q", v))
				elseif seg.t == "p" then
					table.insert(seg_summary, string.format("Player(%s)", seg.n or seg.s))
				end
			end
			print(string.format("    #%d [%s] %s", e.id, time_str, table.concat(seg_summary, ", ")))
		end
	end
end)

return ChatHistory
