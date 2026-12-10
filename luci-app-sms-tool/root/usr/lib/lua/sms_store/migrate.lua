-- Cross-filesystem store migration, v1->v2 merge, fwd state priority merge, and verification.

local nixio = require("nixio")
local fs = require("nixio.fs")
local uci_mod = require("luci.model.uci")
local config = require("sms_store.config")
local storage = require("sms_store.storage")
local json = require("sms_store.json")

local M = {}

local function shallow_copy(t)
	local out = {}
	for k, v in pairs(t) do
		out[k] = v
	end
	return out
end

local function table_empty(t)
	return type(t) ~= "table" or next(t) == nil
end

local function table_count(t)
	local n = 0
	for _ in pairs(t or {}) do
		n = n + 1
	end
	return n
end

local function tables_equal_flat(a, b)
	if table_count(a) ~= table_count(b) then
		return false
	end
	for k, v in pairs(a) do
		if b[k] ~= v then
			return false
		end
	end
	return true
end

function M.load_store_snapshot(store_dir, with_legacy_v1)
	local snap = {
		store_dir = store_dir,
		cards = {},
		aliases = {},
		next_id = 1,
		current_card = "",
		v1_file = nil,
		forward_state = nil,
		exists = (fs.stat(store_dir, "type") == "dir"),
	}
	if not snap.exists then
		return snap
	end

	local idx = storage.read_json_file(store_dir .. "/cards.json")
	if type(idx) == "table" and type(idx.cards) == "table" then
		local nid = idx.next_id
		snap.next_id = (type(nid) == "number" and nid > 0) and math.floor(nid) or 1
		snap.current_card = config.sanitize_card_id(idx.current_card or "")
		for raw_cid, meta in pairs(idx.cards) do
			local cid = config.sanitize_card_id(raw_cid)
			if cid == "" then cid = "default" end
			local mcopy = type(meta) == "table" and shallow_copy(meta) or {}
			mcopy.card_id = cid
			snap.cards[cid] = { meta = mcopy, msg = {}, has_file = false }
		end
	end

	local cards_dir = store_dir .. "/cards"
	if fs.stat(cards_dir, "type") == "dir" then
		local files = {}
		for fn in fs.dir(cards_dir) do
			if fn:sub(-5) == ".json" then
				files[#files + 1] = fn
			end
		end
		table.sort(files)
		for _, fn in ipairs(files) do
			local cid = config.sanitize_card_id(fn:sub(1, -6))
			if cid ~= "" then
				local ok, data = pcall(storage.read_json_file, cards_dir .. "/" .. fn)
				if not ok or type(data) ~= "table" or type(data.msg) ~= "table" then
					config.log_syslog("Skipping unreadable card file " .. cards_dir .. "/" .. fn)
				else
					local entry = snap.cards[cid]
					if not entry then
						entry = { meta = { card_id = cid }, msg = {}, has_file = false }
						snap.cards[cid] = entry
					end
					local msgs = {}
					for _, item in ipairs(data.msg) do
						if type(item) == "table" then
							local icopy = shallow_copy(item)
							icopy.card_id = cid
							msgs[#msgs + 1] = icopy
						end
					end
					entry.msg = msgs
					entry.has_file = true
					entry.meta.card_id = cid
				end
			end
		end
	end

	snap.aliases = storage.read_aliases_file(store_dir .. "/card_aliases.user")
	local fstate = storage.read_json_file(store_dir .. "/" .. config.FORWARD_STATE_NAME)
	if type(fstate) == "table" then
		snap.forward_state = fstate
	end

	if with_legacy_v1 then
		local v1_path = store_dir .. "/messages.json"
		if fs.access(v1_path) then
			local v1 = storage.read_json_file(v1_path)
			local msgs = {}
			if type(v1) == "table" and type(v1.msg) == "table" then
				for _, m in ipairs(v1.msg) do
					if type(m) == "table" then
						msgs[#msgs + 1] = shallow_copy(m)
					end
				end
			end
			if #msgs > 0 then
				local legacy = snap.cards["legacy"]
				if not legacy then
					legacy = {
						meta = {
							card_id = "legacy",
							iccid = "",
							imsi = "",
							cnum = "",
							apn = "",
							carrier = "Legacy Import",
							last_seen = config.now_str(),
							last_probe_ts = 0,
						},
						msg = {},
						has_file = false,
					}
					snap.cards["legacy"] = legacy
				end
				for _, item in ipairs(msgs) do
					item.card_id = "legacy"
					legacy.msg[#legacy.msg + 1] = item
				end
			end
			local max_id = 0
			for _, item in ipairs(msgs) do
				if type(item.index) == "number" and item.index > max_id then
					max_id = item.index
				end
			end
			local v1_next = type(v1) == "table" and v1.next_id or nil
			if type(v1_next) == "number" and v1_next > 0 then
				snap.next_id = math.max(snap.next_id, math.floor(v1_next))
			end
			snap.next_id = math.max(snap.next_id, max_id + 1)
			snap.v1_file = v1_path
		end
	end

	return snap
end

function M.merge_fwd_state(dst_msg, src_msg)
	local s = src_msg.fwd
	if type(s) ~= "table" then
		return
	end
	local d = dst_msg.fwd
	if type(d) ~= "table" then
		dst_msg.fwd = shallow_copy(s)
		return
	end
	local s_prio = config.FORWARD_FINAL_PRIORITY[s.state] or -1
	local d_prio = config.FORWARD_FINAL_PRIORITY[d.state] or -1
	if s_prio > d_prio then
		local merged = shallow_copy(d)
		for k, v in pairs(s) do
			merged[k] = v
		end
		merged.attempts = math.max(config.as_int(d.attempts, 0), config.as_int(s.attempts, 0))
		dst_msg.fwd = merged
	else
		d.attempts = math.max(config.as_int(d.attempts, 0), config.as_int(s.attempts, 0))
		if (not d.error or d.error == "") and s.error and s.error ~= "" then
			d.error = s.error
		end
	end
end

function M.merge_forward_state(src_state, dst_state)
	src_state = type(src_state) == "table" and src_state or {}
	dst_state = type(dst_state) == "table" and dst_state or {}
	local out = shallow_copy(dst_state)
	if out.version == nil then out.version = 1 end

	local merged_counters = {}
	local sc = type(src_state.counters) == "table" and src_state.counters or {}
	local dc = type(dst_state.counters) == "table" and dst_state.counters or {}
	for _, key in ipairs({ "sent", "failed", "skipped" }) do
		merged_counters[key] = math.max(config.as_int(sc[key], 0), config.as_int(dc[key], 0))
	end
	out.counters = merged_counters

	local hist_map = {}
	local hist_order = {}
	for _, st in ipairs({ src_state, dst_state }) do
		if type(st.history) == "table" then
			for _, item in ipairs(st.history) do
				if type(item) == "table" and item.hash then
					local k = tostring(item.hash) .. "\31" .. tostring(item.to or "")
					local prev = hist_map[k]
					if not prev then
						hist_map[k] = shallow_copy(item)
						hist_order[#hist_order + 1] = k
					elseif config.as_epoch(item.ts, 0) > config.as_epoch(prev.ts, 0) then
						hist_map[k] = shallow_copy(item)
					end
				end
			end
		end
	end
	local hist_list = json.array({})
	local start_h = math.max(1, #hist_order - 199)
	for i = start_h, #hist_order do
		hist_list[#hist_list + 1] = hist_map[hist_order[i]]
	end
	out.history = hist_list

	local now = config.now_ts()
	local win_set = {}
	for _, st in ipairs({ src_state, dst_state }) do
		if type(st.rate_window) == "table" then
			for _, v in ipairs(st.rate_window) do
				local ts = config.as_epoch(v, 0)
				if now - ts < 3600 then
					win_set[ts] = true
				end
			end
		end
	end
	local win_all = {}
	for ts in pairs(win_set) do
		win_all[#win_all + 1] = ts
	end
	table.sort(win_all)
	local win_list = json.array({})
	local start_w = math.max(1, #win_all - 499)
	for i = start_w, #win_all do
		win_list[#win_list + 1] = win_all[i]
	end
	out.rate_window = win_list

	out.last_sent_ts = math.max(
		config.as_epoch(src_state.last_sent_ts, 0),
		config.as_epoch(dst_state.last_sent_ts, 0)
	)
	if (not out.last_error or out.last_error == "") and src_state.last_error and src_state.last_error ~= "" then
		out.last_error = src_state.last_error
	else
		out.last_error = out.last_error or ""
	end
	local caps = (type(out.caps) == "table" and next(out.caps) ~= nil) and out.caps
		or ((type(src_state.caps) == "table" and next(src_state.caps) ~= nil) and src_state.caps or {})
	out.caps = json.object(shallow_copy(caps))
	return out
end

function M.merge_snapshots(src, dst)
	local used_indices = {}
	local max_used = 0
	for _, card in pairs(dst.cards) do
		for _, item in ipairs(card.msg) do
			if type(item.index) == "number" then
				used_indices[item.index] = true
				if item.index > max_used then
					max_used = item.index
				end
			end
		end
	end
	local next_id = math.max(src.next_id, dst.next_id, max_used + 1)
	local added = 0

	local src_cids = {}
	for cid in pairs(src.cards) do
		src_cids[#src_cids + 1] = cid
	end
	table.sort(src_cids)

	for _, cid in ipairs(src_cids) do
		local scard = src.cards[cid]
		local dcard = dst.cards[cid]
		if not dcard then
			dcard = { meta = { card_id = cid }, msg = {}, has_file = false }
			dst.cards[cid] = dcard
		end
		for k, sval in pairs(scard.meta) do
			if k ~= "card_id" then
				if dcard.meta[k] == nil or ((dcard.meta[k] == "" or dcard.meta[k] == 0) and sval and sval ~= "" and sval ~= 0) then
					dcard.meta[k] = sval
				end
			end
		end
		dcard.meta.card_id = cid

		local dst_by_fp = {}
		for _, item in ipairs(dcard.msg) do
			dst_by_fp[storage.make_fingerprint(item)] = item
		end
		for _, item in ipairs(scard.msg) do
			local fp = storage.make_fingerprint(item)
			local existing = dst_by_fp[fp]
			if existing then
				M.merge_fwd_state(existing, item)
			else
				local new_item = shallow_copy(item)
				if type(item.fwd) == "table" then
					new_item.fwd = shallow_copy(item.fwd)
				end
				local mi = new_item.index
				if type(mi) ~= "number" or used_indices[mi] then
					mi = next_id
					next_id = next_id + 1
				else
					next_id = math.max(next_id, mi + 1)
				end
				used_indices[mi] = true
				new_item.index = mi
				new_item.card_id = cid
				dcard.msg[#dcard.msg + 1] = new_item
				dst_by_fp[fp] = new_item
				added = added + 1
			end
		end
		if scard.has_file then
			dcard.has_file = true
		end
	end

	local aliases = shallow_copy(src.aliases or {})
	for k, v in pairs(dst.aliases or {}) do
		aliases[k] = v -- existing target entries win
	end
	local current = (dst.current_card and dst.current_card ~= "") and dst.current_card or src.current_card
	if current ~= "" and not dst.cards[current] then
		current = ""
	end
	dst.aliases = aliases
	dst.current_card = current
	dst.next_id = next_id
	if type(src.forward_state) == "table" or type(dst.forward_state) == "table" then
		dst.forward_state = M.merge_forward_state(src.forward_state, dst.forward_state)
	else
		dst.forward_state = nil
	end
	dst.added = added
	return dst
end

function M.cleanup_source_store(src)
	local store_dir = src.store_dir
	for cid, card in pairs(src.cards) do
		if card.has_file then
			local path = storage.card_store_path(store_dir, cid)
			if fs.access(path) then
				local ok, err = fs.unlink(path)
				if not ok then
					config.log_syslog("Failed to remove old card file " .. path .. ": " .. tostring(err))
				end
			end
		end
	end

	for _, name in ipairs({ "cards.json", "card_aliases.user", config.FORWARD_STATE_NAME }) do
		local path = store_dir .. "/" .. name
		if fs.access(path) then
			local ok, err = fs.unlink(path)
			if not ok then
				config.log_syslog("Failed to remove old store file " .. path .. ": " .. tostring(err))
			end
		end
	end

	if src.v1_file and fs.access(src.v1_file) then
		local bak_path = src.v1_file .. ".v1.bak"
		if fs.access(bak_path) then
			pcall(fs.unlink, src.v1_file)
		else
			pcall(fs.rename, src.v1_file, bak_path)
		end
	end

	local cards_dir = store_dir .. "/cards"
	if fs.stat(cards_dir, "type") == "dir" then
		local empty = true
		for _ in fs.dir(cards_dir) do
			empty = false
			break
		end
		if empty then
			pcall(fs.rmdir, cards_dir)
		end
	end
	config.log_syslog("Removed migrated data files from old store dir " .. store_dir)
end

function M.commit_uci_store_dir(store_dir)
	local c = uci_mod.cursor()
	local ok1 = c:set("sms_tool", "general", "store_dir", store_dir)
	if not ok1 then
		error("Failed to write UCI: set sms_tool.general.store_dir")
	end
	local ok2 = c:commit("sms_tool")
	if not ok2 then
		error("Failed to write UCI: commit sms_tool")
	end
end

function M.migrate_store(old_dir, new_dir, set_uci)
	local old_norm, old_err = config.validate_store_dir(old_dir)
	if not old_norm then
		error("Invalid source directory: " .. tostring(old_err))
	end
	local new_norm, new_err = config.validate_store_dir(new_dir)
	if not new_norm then
		error("Invalid target directory: " .. tostring(new_err))
	end
	if old_norm == new_norm then
		return {
			ok = true,
			from = old_norm,
			to = new_norm,
			migrated = false,
			messages_added = 0,
			messages_total = 0,
			message = "Source and target directories are identical; no migration needed",
		}
	end
	if config.is_parent_or_child(old_norm, new_norm) then
		error("Source and target directories cannot be parent/child of each other")
	end

	-- Resolve symlinks to prevent migrating a directory onto itself or its own ancestor/child
	local old_real = config.resolve_realpath(old_norm)
	local new_real = config.resolve_realpath(new_norm)
	if old_real == new_real then
		error("Source and target directories resolve via symlink to the same directory")
	end
	if config.is_parent_or_child(old_real, new_real) then
		error("Resolved paths of source and target directories cannot be parent/child of each other")
	end

	-- Always validate target mount readiness and writability before any early return
	if not config.is_storage_path_ready(new_norm) then
		error("Target partition is not mounted: " .. new_norm)
	end

	local probe_path = new_norm .. "/.migrate_probe_" .. tostring(nixio.getpid and nixio.getpid() or 0) .. "_" .. tostring(os.time())
	local probe_ok, probe_err = pcall(function()
		local mk_ok, mk_err = fs.mkdirr(new_norm)
		if not mk_ok and fs.stat(new_norm, "type") ~= "dir" then
			error(tostring(mk_err or "mkdir failed"))
		end
		local fd, oerr = nixio.open(probe_path, nixio.open_flags("wronly", "creat", "trunc"), "600")
		if not fd then
			error(tostring(oerr or "open failed"))
		end
		local wok, werr = fd:write("ok")
		if not wok then
			fd:close()
			error(tostring(werr or "write failed"))
		end
		fd:sync()
		fd:close()
		fs.unlink(probe_path)
	end)
	if not probe_ok then
		pcall(fs.unlink, probe_path)
		error("Target directory is not writable: " .. tostring(probe_err))
	end

	if fs.stat(old_norm, "type") ~= "dir" then
		if set_uci then
			M.commit_uci_store_dir(new_norm)
		end
		return {
			ok = true,
			from = old_norm,
			to = new_norm,
			migrated = false,
			messages_added = 0,
			messages_total = 0,
			message = "Source directory " .. old_norm .. " does not exist; switched to " .. new_norm,
		}
	end

	local src = M.load_store_snapshot(old_norm, true)
	local dst = M.load_store_snapshot(new_norm, false)
	if table_empty(src.cards) and table_empty(src.aliases) and type(src.forward_state) ~= "table" then
		if set_uci then
			M.commit_uci_store_dir(new_norm)
		end
		return {
			ok = true,
			from = old_norm,
			to = new_norm,
			migrated = false,
			messages_added = 0,
			messages_total = 0,
			message = "No local archive to migrate in " .. old_norm .. "; switched to " .. new_norm,
		}
	end

	local has_fstate = (type(src.forward_state) == "table") or (type(dst.forward_state) == "table")
	local merged = M.merge_snapshots(src, dst)
	local added = merged.added

	-- Write merged archive into target directory atomically per file
	fs.mkdirr(new_norm .. "/cards")
	local index_out = {
		version = 2,
		next_id = merged.next_id,
		current_card = merged.current_card,
		cards = json.object({}),
	}
	for cid, card in pairs(merged.cards) do
		local meta = shallow_copy(card.meta)
		meta.card_id = cid
		index_out.cards[cid] = meta
	end
	storage.save_json_atomic(new_norm .. "/cards.json", index_out)
	for cid, card in pairs(merged.cards) do
		if #card.msg > 0 or card.has_file then
			storage.save_json_atomic(
				storage.card_store_path(new_norm, cid),
				{ card_id = cid, msg = json.array(card.msg) }
			)
		end
	end
	if not table_empty(merged.aliases) then
		storage.write_aliases_file(new_norm .. "/card_aliases.user", merged.aliases)
	end
	local fstate = has_fstate and merged.forward_state or nil
	if type(fstate) == "table" then
		storage.save_json_atomic(new_norm .. "/" .. config.FORWARD_STATE_NAME, fstate)
	end

	-- Verify by reading target back from disk
	local check = M.load_store_snapshot(new_norm, false)
	if not check.exists or (not table_empty(merged.cards) and table_empty(check.cards)) then
		error("Verification failed: cannot read target cards.json")
	end
	if check.next_id < merged.next_id then
		error("Verification failed: next_id mismatch")
	end
	local total = 0
	for cid, card in pairs(merged.cards) do
		total = total + #card.msg
		if #card.msg > 0 or card.has_file then
			local actual = check.cards[cid]
			if not actual then
				error("Verification failed: target card file missing (" .. cid .. ".json)")
			end
			if #actual.msg ~= #card.msg then
				error("Verification failed: message count mismatch for " .. cid
					.. " (" .. tostring(#actual.msg) .. " != " .. tostring(#card.msg) .. ")")
			end
		end
	end
	if not table_empty(merged.aliases) and not tables_equal_flat(check.aliases, merged.aliases) then
		error("Verification failed: target card_aliases.user mismatch")
	end
	if has_fstate and type(check.forward_state) ~= "table" then
		error("Verification failed: target forward_state.json missing or corrupted")
	end

	if set_uci then
		M.commit_uci_store_dir(new_norm)
	end

	M.cleanup_source_store(src)

	return {
		ok = true,
		from = old_norm,
		to = new_norm,
		migrated = true,
		cards = table_count(merged.cards),
		messages_added = added,
		messages_total = total,
		aliases = table_count(merged.aliases),
		message = "Migrated " .. tostring(added) .. " SMS message(s) to " .. new_norm
			.. " (total " .. tostring(total) .. ")",
	}
end

return M
