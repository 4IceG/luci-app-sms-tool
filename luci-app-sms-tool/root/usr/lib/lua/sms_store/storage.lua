-- Local multi-SIM JSON archive I/O, aliases, v1->v2 index bootstrap, and card helpers.

local nixio = require("nixio")
local fs = require("nixio.fs")
local config = require("sms_store.config")
local json = require("sms_store.json")

local M = {}

local tmp_seq = 0

local function make_temp_path(parent, prefix, suffix)
	tmp_seq = tmp_seq + 1
	local pid = nixio.getpid and nixio.getpid() or 0
	return parent .. "/" .. prefix .. tostring(pid) .. "_" .. tostring(os.time()) .. "_" .. tostring(tmp_seq) .. suffix
end

local function write_file_atomic(path, content, mode)
	local parent = path:match("^(.*)/[^/]+$") or "."
	fs.mkdirr(parent)
	local tmp_path = make_temp_path(parent, ".tmp_", ".tmp")
	local flags = nixio.open_flags("wronly", "creat", "trunc")
	local fd, err = nixio.open(tmp_path, flags, mode or "600")
	if not fd then
		error("open temp file failed: " .. tostring(err))
	end
	local ok, werr = pcall(function()
		local pos = 1
		local len = #content
		while pos <= len do
			local written, e = fd:write(content:sub(pos))
			if not written then
				error("write failed: " .. tostring(e))
			end
			pos = pos + written
		end
		fd:sync()
	end)
	fd:close()
	if not ok then
		pcall(fs.unlink, tmp_path)
		error(werr)
	end
	-- Best-effort chmod (vfat/exfat/cifs volumes do not support POSIX permission bits)
	pcall(fs.chmod, tmp_path, mode or "600")
	local rok, rerr = fs.rename(tmp_path, path)
	if not rok then
		pcall(fs.unlink, tmp_path)
		error("rename failed: " .. tostring(rerr))
	end
end

function M.save_json_atomic(path, data)
	local text = json.encode(data, true) .. "\n"
	write_file_atomic(path, text, "600")
end

function M.card_store_path(store_dir, card_id)
	local safe = config.sanitize_card_id(card_id)
	if safe == "" then safe = "default" end
	return store_dir .. "/cards/" .. safe .. ".json"
end

function M.card_file_path(card_id)
	local safe = config.sanitize_card_id(card_id)
	if safe == "" then safe = "default" end
	return config.CARDS_DIR .. "/" .. safe .. ".json"
end

function M.read_json_file(path)
	if not fs.access(path) then
		return nil
	end
	local raw = fs.readfile(path)
	if not raw then
		error("Failed to read " .. path)
	end
	local data = json.decode(raw)
	if data == nil then
		error("Failed to read " .. path .. ": invalid JSON")
	end
	return data
end

function M.read_aliases_file(path)
	local aliases = {}
	if not fs.access(path) then
		return aliases
	end
	local raw = fs.readfile(path)
	if not raw then
		return aliases
	end
	for line in raw:gmatch("[^\r\n]+") do
		line = line:gsub("^%s+", ""):gsub("%s+$", "")
		if line ~= "" and line:sub(1, 1) ~= "#" then
			local k, v = line:match("^([^;]+);(.*)$")
			if not k then
				k, v = line:match("^([^=]+)=(.*)$")
			end
			if k and v then
				k = config.sanitize_card_id(k)
				v = v:gsub("^%s+", ""):gsub("%s+$", "")
				if k ~= "" and v ~= "" then
					aliases[k] = v
				end
			end
		end
	end
	return aliases
end

function M.write_aliases_file(path, aliases)
	local keys = {}
	for k in pairs(aliases or {}) do
		keys[#keys + 1] = k
	end
	table.sort(keys)
	local lines = {}
	for _, k in ipairs(keys) do
		lines[#lines + 1] = k .. ";" .. tostring(aliases[k]) .. "\n"
	end
	write_file_atomic(path, table.concat(lines), "644")
end

function M.load_aliases()
	return M.read_aliases_file(config.ALIASES_FILE)
end

function M.load_card_store(card_id)
	local safe = config.sanitize_card_id(card_id)
	if safe == "" then safe = "default" end
	local path = M.card_file_path(safe)
	if not fs.access(path) then
		return { card_id = safe, msg = json.array({}) }
	end
	local raw = fs.readfile(path)
	if not raw then
		config.log_syslog("Failed to read " .. path)
		return { card_id = safe, msg = json.array({}) }
	end
	local data = json.decode(raw)
	if type(data) ~= "table" or type(data.msg) ~= "table" then
		return { card_id = safe, msg = json.array({}) }
	end
	data.card_id = safe
	json.array(data.msg)
	return data
end

function M.save_card_store(card_id, data)
	local safe = config.sanitize_card_id(card_id)
	if safe == "" then safe = "default" end
	data.card_id = safe
	data.msg = json.array(data.msg or {})
	M.save_json_atomic(M.card_file_path(safe), data)
end

function M.load_index()
	if fs.access(config.INDEX_FILE) then
		local raw = fs.readfile(config.INDEX_FILE)
		local idx = raw and json.decode(raw) or nil
		if type(idx) == "table" and type(idx.cards) == "table" then
			if type(idx.next_id) ~= "number" or idx.next_id < 1 then
				idx.next_id = 1
			end
			json.object(idx.cards)
			return idx
		elseif raw then
			config.log_syslog("Failed to load " .. config.INDEX_FILE)
		end
	end
	return nil
end

function M.ensure_v2_index()
	local idx = M.load_index()
	if idx then
		return idx
	end

	if not config.is_storage_path_ready() then
		config.log_syslog("Store dir " .. config.STORE_DIR .. " is not ready (mount missing), skip index creation")
		return {
			version = 2,
			next_id = 1,
			current_card = "",
			cards = json.object({}),
		}
	end

	fs.mkdirr(config.CARDS_DIR)

	idx = {
		version = 2,
		next_id = 1,
		current_card = "",
		cards = json.object({}),
	}

	if fs.access(config.LEGACY_V1_FILE) then
		local ok, err = pcall(function()
			local raw = fs.readfile(config.LEGACY_V1_FILE)
			local v1 = raw and json.decode(raw) or nil
			local msgs = (type(v1) == "table" and type(v1.msg) == "table") and v1.msg or {}
			local clean_msgs = json.array({})
			local max_id = 0
			for _, m in ipairs(msgs) do
				if type(m) == "table" then
					m.card_id = "legacy"
					if type(m.index) == "number" and m.index > max_id then
						max_id = m.index
					end
					clean_msgs[#clean_msgs + 1] = m
				end
			end
			local next_id = (type(v1) == "table" and type(v1.next_id) == "number") and v1.next_id or (max_id + 1)
			if next_id <= max_id then
				next_id = max_id + 1
			end
			idx.next_id = next_id
			if #clean_msgs > 0 then
				M.save_card_store("legacy", { card_id = "legacy", msg = clean_msgs })
				idx.cards["legacy"] = {
					card_id = "legacy",
					iccid = "",
					imsi = "",
					cnum = "",
					apn = "",
					carrier = "Legacy Import",
					last_seen = config.now_str(),
					last_probe_ts = 0,
				}
			end
			local bak_path = config.LEGACY_V1_FILE .. ".v1.bak"
			if not fs.access(bak_path) then
				fs.rename(config.LEGACY_V1_FILE, bak_path)
			end
			config.log_syslog("Migrated " .. tostring(#clean_msgs) .. " legacy SMS into cards/legacy.json")
		end)
		if not ok then
			config.log_syslog("Failed to migrate v1 store: " .. tostring(err))
		end
	end

	M.save_json_atomic(config.INDEX_FILE, idx)
	return idx
end

function M.save_index(idx)
	json.object(idx.cards)
	M.save_json_atomic(config.INDEX_FILE, idx)
end

function M.format_card_labels(card_id, meta, aliases)
	meta = meta or {}
	aliases = aliases or {}
	if card_id == "legacy" then
		local alias = aliases["legacy"]
		return (alias or "Legacy Import (Unassigned)"), (alias or "Legacy")
	end

	local iccid = tostring(meta.iccid or "")
	local imsi = tostring(meta.imsi or "")
	local cnum = tostring(meta.cnum or "")
	local apn = tostring(meta.apn or "")
	local carrier = tostring(meta.carrier or "")

	local alias = aliases[card_id]
		or (iccid ~= "" and aliases[iccid] or nil)
		or (imsi ~= "" and aliases[imsi] or nil)
	local tail = #iccid >= 4 and iccid:sub(-4) or card_id:sub(-4)

	if alias then
		local parts = { alias }
		if carrier ~= "" and not alias:find(carrier, 1, true) then
			parts[#parts + 1] = carrier
		end
		if apn ~= "" and not alias:find(apn, 1, true) then
			parts[#parts + 1] = "[" .. apn .. "]"
		end
		return table.concat(parts, " "), alias
	end

	if cnum ~= "" then
		local full = cnum
		if carrier ~= "" then
			full = full .. " - " .. carrier
		end
		if apn ~= "" then
			full = full .. " [" .. apn .. "]"
		end
		return full, cnum
	end

	local title = carrier ~= "" and carrier or "SIM"
	local full = tail ~= "" and (title .. " (#" .. tail .. ")") or title
	if apn ~= "" then
		full = full .. " [" .. apn .. "]"
	end
	local badge = tail ~= "" and (title .. "-" .. tail) or title
	return full, badge
end

function M.make_fingerprint(item)
	local ts = item.timestamp_full
	if not ts or ts == "" then
		ts = item.timestamp or ""
	end
	return table.concat({
		tostring(item.sender or ""),
		tostring(ts),
		item.reference ~= nil and tostring(item.reference) or "<nil>",
		item.part ~= nil and tostring(item.part) or "<nil>",
		item.total ~= nil and tostring(item.total) or "<nil>",
		tostring(item.content or ""),
	}, "\31")
end

function M.resolve_target_cards(idx, card_arg)
	local req = (card_arg and card_arg ~= "") and config.sanitize_card_id(card_arg) or config.get_default_card_view()
	if req == "all" then
		local ids = {}
		local seen = {}
		for cid in pairs(idx.cards or {}) do
			ids[#ids + 1] = cid
			seen[cid] = true
		end
		-- Also pick up any orphaned card files
		if fs.stat(config.CARDS_DIR, "type") == "dir" then
			local files = {}
			for fn in fs.dir(config.CARDS_DIR) do
				if fn:sub(-5) == ".json" then
					files[#files + 1] = fn
				end
			end
			table.sort(files)
			for _, fn in ipairs(files) do
				local cid = config.sanitize_card_id(fn:sub(1, -6))
				if cid ~= "" and not seen[cid] then
					ids[#ids + 1] = cid
					seen[cid] = true
				end
			end
		end
		table.sort(ids)
		return ids
	end

	if req == "current" then
		local cur = idx.current_card or ""
		return cur ~= "" and { cur } or {}
	end

	return req ~= "" and { req } or {}
end

return M
