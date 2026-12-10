-- Modem AT probing, SIM identity resolution, ME storage guard, and sms_tool capabilities.

local fs = require("nixio.fs")
local config = require("sms_store.config")
local storage = require("sms_store.storage")
local json = require("sms_store.json")

local M = {}

function M.run_sms_tool(args, timeout)
	local argv = { "sms_tool" }
	for i = 1, #args do
		argv[#argv + 1] = tostring(args[i])
	end
	return config.exec_argv(argv, timeout or 15)
end

function M.probe_iccid(port)
	for _, cmd in ipairs({ "AT+QCCID", "AT+CCID" }) do
		local res = M.run_sms_tool({ "-d", port, "at", cmd }, 8)
		local out = res.stdout or ""
		local id = out:match('%+Q?CCID:%s*"?([0-9A-Fa-f]+)"?')
			or out:match('%+ICCID:%s*"?([0-9A-Fa-f]+)"?')
		if id and #id >= 10 and #id <= 24 then
			return id:upper()
		end
	end
	return ""
end

function M.probe_imsi(port)
	local res = M.run_sms_tool({ "-d", port, "at", "AT+CIMI" }, 8)
	for line in (res.stdout or ""):gmatch("[^\r\n]+") do
		line = line:gsub("^%s+", ""):gsub("%s+$", "")
		if line:match("^%d+$") and #line >= 14 and #line <= 16 then
			return line
		end
	end
	return ""
end

function M.probe_cnum(port)
	local res = M.run_sms_tool({ "-d", port, "at", "AT+CNUM" }, 8)
	local num = (res.stdout or ""):match('%+CNUM:%s*[^,]*,%s*"([^"]+)"')
	if num then
		num = num:gsub("^%s+", ""):gsub("%s+$", "")
		if num ~= "" and num:match("%d%d%d") then
			return num
		end
	end
	return ""
end

function M.probe_apn(port)
	local res = M.run_sms_tool({ "-d", port, "at", "AT+CGDCONT?" }, 8)
	local apn = (res.stdout or ""):match('%+CGDCONT:%s*1,%s*"[^"]*",%s*"([^"]*)"')
	if apn then
		return apn:gsub("^%s+", ""):gsub("%s+$", "")
	end
	return ""
end

function M.probe_carrier(port, imsi)
	if imsi and #imsi >= 5 then
		local plmn = imsi:sub(1, 5)
		if config.PLMN_CARRIERS[plmn] then
			return config.PLMN_CARRIERS[plmn]
		end
	end
	local res = M.run_sms_tool({ "-d", port, "at", "AT+COPS?" }, 8)
	local op = (res.stdout or ""):match('%+COPS:%s*%d+,%s*%d+,%s*"([^"]+)"')
	if op then
		return op:gsub("^%s+", ""):gsub("%s+$", "")
	end
	return ""
end

function M.compute_card_id(mode, iccid, imsi, cnum, apn)
	local s_iccid = config.sanitize_card_id(iccid)
	local s_imsi = config.sanitize_card_id(imsi)
	local s_cnum = tostring(cnum or ""):gsub("[^0-9]", "")
	local s_apn = config.sanitize_card_id(tostring(apn or ""):lower())

	if mode == "cnum" then
		if s_cnum ~= "" then return s_cnum end
		if s_iccid ~= "" then return s_iccid end
		if s_imsi ~= "" then return s_imsi end
		if s_apn ~= "" then return s_apn end
		return "default"
	end
	if mode == "apn" then
		if s_apn ~= "" then return s_apn end
		if s_iccid ~= "" then return s_iccid end
		if s_imsi ~= "" then return s_imsi end
		return "default"
	end
	-- Default: iccid
	if s_iccid ~= "" then return s_iccid end
	if s_imsi ~= "" then return s_imsi end
	if s_apn ~= "" then return s_apn end
	return "default"
end

function M.detect_and_update_current_card(idx, port, force_full)
	if not config.is_storage_path_ready() then
		return idx.current_card or ""
	end
	if not fs.access(port) then
		return idx.current_card or ""
	end

	local mode = config.get_card_key_mode()
	local iccid = M.probe_iccid(port)
	local now_ts = config.now_ts()

	local cur_id = idx.current_card or ""
	local cur_meta = (cur_id ~= "" and idx.cards) and idx.cards[cur_id] or nil
	if not force_full
		and mode == "iccid"
		and iccid ~= ""
		and cur_meta
		and cur_meta.iccid == iccid
		and (now_ts - config.as_epoch(cur_meta.last_probe_ts, 0)) < config.CARD_META_REFRESH_INTERVAL
	then
		return cur_id
	end

	local imsi = M.probe_imsi(port)
	if iccid == "" and imsi == "" then
		return cur_id
	end

	local cnum = M.probe_cnum(port)
	local apn = M.probe_apn(port)
	local carrier = M.probe_carrier(port, imsi)
	local card_id = M.compute_card_id(mode, iccid, imsi, cnum, apn)

	local prev = (idx.cards and idx.cards[card_id]) or {}
	local new_meta = {
		card_id = card_id,
		iccid = iccid ~= "" and iccid or (prev.iccid or ""),
		imsi = imsi ~= "" and imsi or (prev.imsi or ""),
		cnum = cnum ~= "" and cnum or (prev.cnum or ""),
		apn = apn ~= "" and apn or (prev.apn or ""),
		carrier = carrier ~= "" and carrier or (prev.carrier or ""),
		last_seen = config.now_str(),
		last_probe_ts = now_ts,
	}

	local changed = (idx.current_card ~= card_id)
	if not changed then
		for _, k in ipairs({ "iccid", "imsi", "cnum", "apn", "carrier" }) do
			if (prev[k] or "") ~= (new_meta[k] or "") then
				changed = true
				break
			end
		end
	end

	idx.current_card = card_id
	idx.cards = json.object(idx.cards or {})
	idx.cards[card_id] = new_meta
	if not fs.access(storage.card_file_path(card_id)) then
		storage.save_card_store(card_id, { card_id = card_id, msg = json.array({}) })
		changed = true
	end
	if changed or (now_ts - config.as_epoch(prev.last_probe_ts, 0)) >= config.CARD_META_REFRESH_INTERVAL then
		storage.save_index(idx)
	end
	if changed then
		config.log_syslog("Active SIM card: card_id=" .. card_id .. " carrier=" .. new_meta.carrier .. " apn=" .. new_meta.apn)
	end
	return card_id
end

function M.parse_storage_status(output)
	local stype, used, total = tostring(output or ""):match("Storage type:%s*(%w+),%s*used:%s*(%d+),%s*total:%s*(%d+)")
	if not stype then
		return nil
	end
	return stype, tonumber(used), tonumber(total)
end

function M.ensure_modem_receive_me(port)
	local res = M.run_sms_tool({ "-d", port, "at", "AT+CPMS?" }, 10)
	local m1, m2, m3 = (res.stdout or ""):match('%+CPMS:%s*"(%w+)",%d+,%d+,"(%w+)",%d+,%d+,"(%w+)",%d+,%d+')
	if m3 and m3 ~= "ME" then
		M.run_sms_tool({ "-d", port, "at", 'AT+CPMS="ME","ME","ME"' }, 10)
		config.log_syslog("Reset modem CPMS receive storage from " .. m3 .. " to ME")
	end
end

function M.sms_tool_caps()
	local res = config.exec_argv({ "sms_tool", "-Z" }, 10)
	local usage = (res.stdout or "") .. "\n" .. (res.stderr or "")
	return {
		multipart_ucs2 = (usage:find("-c coding scheme", 1, true) ~= nil),
		timeout_option = (usage:find("-t <seconds>", 1, true) ~= nil),
	}
end

function M.sms_tool_mtime()
	local mt = fs.stat(config.SMS_TOOL_BIN, "mtime")
	return tonumber(mt) or 0
end

function M.get_cached_sms_tool_caps(state, now)
	now = now and math.floor(now) or config.now_ts()
	local mtime = M.sms_tool_mtime()
	if type(state) == "table" and type(state.caps) == "table" then
		local cached = state.caps
		if cached.multipart_ucs2 ~= nil
			and config.as_epoch(cached.bin_mtime, -1) == mtime
			and now - config.as_epoch(cached.checked_ts, 0) < config.CAPS_CACHE_TTL
		then
			return {
				multipart_ucs2 = cached.multipart_ucs2 == true,
				timeout_option = cached.timeout_option == true,
			}
		end
	end
	local caps = M.sms_tool_caps()
	if type(state) == "table" then
		state.caps = {
			multipart_ucs2 = caps.multipart_ucs2 == true,
			timeout_option = caps.timeout_option == true,
			bin_mtime = mtime,
			checked_ts = now,
		}
	end
	return caps
end

return M
