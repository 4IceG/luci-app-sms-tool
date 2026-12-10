-- Per-ICCID SMS forwarding rules, state tracking, loop/rate guards, and queue sender.

local fs = require("nixio.fs")
local config = require("sms_store.config")
local encoding = require("sms_store.encoding")
local modem = require("sms_store.modem")
local storage = require("sms_store.storage")
local json = require("sms_store.json")

local M = {}

local function trim(s)
	return tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

function M.get_forward_settings(values)
	if values == nil then
		local _t
		_t, values = config.uci_dump()
	end
	local general = (type(values) == "table" and type(values.general) == "table") and values.general or {}
	local sendport = trim(general.forward_sendport)
	if sendport == "" then sendport = trim(general.sendport) end
	if sendport == "" then sendport = config.DEFAULT_PORT end

	local long_mode = trim(general.forward_long_mode):lower()
	if long_mode ~= "truncate" and long_mode ~= "split" and long_mode ~= "skip" then
		long_mode = "truncate"
	end
	local scope = trim(general.forward_scope):lower()
	if scope ~= "current" and scope ~= "all" then
		scope = "current"
	end
	local tpl = general.forward_template
	if not tpl or tpl == "" then
		tpl = config.DEFAULT_FORWARD_TEMPLATE
	end
	return {
		enable = config.as_flag(general.forward_enable, false),
		sendport = sendport,
		use_template = config.as_flag(general.forward_use_template, true),
		template = tpl,
		add_prefix = config.as_flag(general.prefix, false),
		prefix_number = trim(general.pnumber):gsub("%D", ""),
		max_per_run = config.as_int(general.forward_max_per_run, 3, 1, 100),
		max_per_hour = config.as_int(general.forward_max_per_hour, 30, 0, 1000),
		min_interval = config.as_int(general.forward_min_interval, 3, 0, 3600),
		retry_max = config.as_int(general.forward_retry_max, 3, 0, 20),
		retry_backoff = config.as_int(general.forward_retry_backoff, 120, 10, 86400),
		merge_wait = config.as_int(general.forward_merge_wait, 180, 0, 86400),
		max_parts = config.as_int(general.forward_max_parts, 6, 1, 50),
		long_mode = long_mode,
		scope = scope,
		dry_run = config.as_flag(general.forward_dry_run, false),
		self_numbers = config.split_terms(general.forward_self_numbers),
		allow_senders = config.split_terms(general.forward_allow_senders),
		block_senders = config.split_terms(general.forward_block_senders),
	}
end

function M.load_forward_rules(types, values)
	if types == nil or values == nil then
		types, values = config.uci_dump()
	end
	local rules = json.array({})
	local secs = {}
	for sec in pairs(types or {}) do
		secs[#secs + 1] = sec
	end
	table.sort(secs)
	for _, sec in ipairs(secs) do
		if types[sec] == "forward" then
			local opts = (values and values[sec]) or {}
			local iccid = encoding.normalize_iccid_key(opts.iccid or "")
			local target = encoding.normalize_forward_target(opts.target or "")
			if target ~= "" then
				rules[#rules + 1] = {
					section = sec,
					iccid = iccid,
					target = target,
					enabled = config.as_flag(opts.enabled, true),
					note = opts.note or "",
				}
			end
		end
	end
	return rules
end

function M.find_forward_rule(rules, card_id, meta)
	local keys = {}
	local iccid = encoding.normalize_iccid_key((meta and meta.iccid) or "")
	local cid = encoding.normalize_iccid_key(card_id or "")
	if iccid ~= "" then
		keys[#keys + 1] = iccid
	end
	if cid ~= "" and cid ~= iccid then
		keys[#keys + 1] = cid
	end
	for _, key in ipairs(keys) do
		for _, rule in ipairs(rules or {}) do
			if rule.iccid == key then
				return rule
			end
		end
	end
	for _, rule in ipairs(rules or {}) do
		if rule.iccid == "*" then
			return rule
		end
	end
	return nil
end

function M.load_forward_state()
	local data = nil
	if fs.access(config.FORWARD_STATE_FILE) then
		local raw = fs.readfile(config.FORWARD_STATE_FILE)
		if raw then
			data = json.decode(raw)
		end
		if type(data) ~= "table" then
			config.log_syslog("Failed to load " .. config.FORWARD_STATE_FILE)
			data = nil
		end
	end
	if type(data) ~= "table" then
		data = {}
	end
	if data.version == nil then data.version = 1 end
	if type(data.counters) ~= "table" then
		data.counters = { sent = 0, failed = 0, skipped = 0 }
	end
	if type(data.history) ~= "table" then data.history = {} end
	json.array(data.history)
	if type(data.rate_window) ~= "table" then data.rate_window = {} end
	json.array(data.rate_window)
	if data.last_error == nil then data.last_error = "" end
	if data.last_sent_ts == nil then data.last_sent_ts = 0 end
	if type(data.caps) ~= "table" then data.caps = {} end
	json.object(data.caps)
	return data
end

function M.save_forward_state(state)
	if not config.is_storage_path_ready() then
		return
	end
	local now = config.now_ts()
	local kept_hist = {}
	for _, item in ipairs(state.history or {}) do
		if type(item) == "table" and now - config.as_epoch(item.ts, 0) <= 86400 then
			kept_hist[#kept_hist + 1] = item
		end
	end
	local trimmed_hist = json.array({})
	for i = math.max(1, #kept_hist - 199), #kept_hist do
		trimmed_hist[#trimmed_hist + 1] = kept_hist[i]
	end
	state.history = trimmed_hist

	local kept_win = {}
	for _, t in ipairs(state.rate_window or {}) do
		if now - config.as_epoch(t, 0) <= 3600 then
			kept_win[#kept_win + 1] = t
		end
	end
	local trimmed_win = json.array({})
	for i = math.max(1, #kept_win - 499), #kept_win do
		trimmed_win[#trimmed_win + 1] = kept_win[i]
	end
	state.rate_window = trimmed_win
	json.object(state.caps)

	local ok, err = pcall(storage.save_json_atomic, config.FORWARD_STATE_FILE, state)
	if not ok then
		config.log_syslog("Failed to save " .. config.FORWARD_STATE_FILE .. ": " .. tostring(err))
	end
end

function M.sender_filtered(sender, settings)
	local value = tostring(sender or ""):lower()
	local blocked = settings.block_senders or {}
	if #blocked > 0 then
		for _, term in ipairs(blocked) do
			if term ~= "" and value:find(term, 1, true) then
				return "blocked"
			end
		end
	end
	local allow = settings.allow_senders or {}
	if #allow > 0 then
		for _, term in ipairs(allow) do
			if term ~= "" and value:find(term, 1, true) then
				return ""
			end
		end
		return "not_allowed"
	end
	return ""
end

function M.resolve_dial_target(target, settings)
	local raw = encoding.normalize_forward_target(target or "")
	if raw == "" then
		return ""
	end
	if raw:sub(1, 1) == "+" or raw:sub(1, 2) == "00" then
		return raw
	end
	if #raw <= 5 then
		return raw
	end
	local add_prefix = type(settings) == "table" and settings.add_prefix == true
	local pnum = type(settings) == "table" and tostring(settings.prefix_number or ""):gsub("%D", "") or ""
	if not add_prefix or pnum == "" then
		return raw
	end
	if raw:sub(1, #pnum) == pnum and #raw > #pnum + 5 then
		return raw
	end
	if #pnum + #raw > 20 then
		return raw
	end
	return pnum .. raw
end

function M.self_numbers(settings, rule, meta)
	local numbers = {}
	local candidates = {}
	for _, raw in ipairs(settings.self_numbers or {}) do
		candidates[#candidates + 1] = raw
	end
	if rule and rule.target then
		candidates[#candidates + 1] = rule.target
		local dial = M.resolve_dial_target(rule.target, settings)
		if dial ~= "" and dial ~= rule.target then
			candidates[#candidates + 1] = dial
		end
	end
	if meta and meta.cnum then
		candidates[#candidates + 1] = meta.cnum
	end
	for _, raw in ipairs(candidates) do
		for variant in pairs(encoding.phone_variants(raw)) do
			numbers[variant] = true
		end
	end
	return numbers
end

function M.is_self_sender(sender, numbers)
	for variant in pairs(encoding.phone_variants(sender)) do
		if numbers[variant] then
			return true
		end
	end
	return false
end

function M.history_hit(state, target, content, window)
	window = window or 900
	local now = config.now_ts()
	local want_pair = encoding.state_hash(tostring(target) .. "|" .. tostring(content))
	local want_text = encoding.state_hash(tostring(content))
	for _, item in ipairs(state.history or {}) do
		if type(item) == "table" and now - config.as_epoch(item.ts, 0) <= window then
			if item.text_hash == want_text or item.hash == want_pair then
				return true
			end
		end
	end
	return false
end

function M.render_forward_text(template, job, rule, meta, aliases)
	local _full, badge = storage.format_card_labels(job.cid, meta or {}, aliases)
	local idx_list = {}
	for _, m in ipairs(job.msgs or {}) do
		idx_list[#idx_list + 1] = tostring(m.index or "")
	end
	local values = {
		card = badge,
		sender = job.sender or "",
		content = job.content or "",
		time = job.time or "",
		index = table.concat(idx_list, ","),
		iccid = ((meta and meta.iccid and meta.iccid ~= "") and meta.iccid) or (rule and rule.iccid) or "",
	}
	local out = (template and template ~= "") and template or config.DEFAULT_FORWARD_TEMPLATE
	-- Single-pass placeholder substitution so {content} containing "{sender}" is never re-expanded
	out = out:gsub("{([%w_]+)}", function(key)
		local v = values[key]
		if v ~= nil then
			return tostring(v)
		end
		return "{" .. key .. "}"
	end)
	return out
end

function M.run_send(port, target, text, timeout, caps)
	timeout = timeout or 60
	local est_parts = encoding.estimate_sms_parts(text)
	local proc_timeout = math.min(150, math.max(timeout, est_parts * 18 + 15))
	local argv = { "sms_tool" }
	if type(caps) == "table" and caps.timeout_option then
		argv[#argv + 1] = "-t"
		argv[#argv + 1] = "15"
	end
	argv[#argv + 1] = "-d"
	argv[#argv + 1] = port
	argv[#argv + 1] = "send"
	argv[#argv + 1] = target
	argv[#argv + 1] = text

	local res = config.exec_argv(argv, proc_timeout)
	local out = res.stdout or ""
	local err = res.stderr or ""
	local combined = out .. "\n" .. err
	local sent_parts = 0
	for pnum in out:gmatch("sms part (%d+)/%d+ sent successfully") do
		sent_parts = math.max(sent_parts, config.as_int(pnum, 0))
	end
	if out:find("sms sent successfully", 1, true) or out:find("sms sent sucessfully", 1, true) then
		sent_parts = math.max(sent_parts, 1)
	end

	local failure = ""
	local detail_src = (err ~= "" and err or out):gsub("^%s+", ""):gsub("%s+$", "")
	if combined:find("+CMS ERROR", 1, true) then
		failure = detail_src:sub(1, 200)
	elseif combined:match("^%s*ERROR") or combined:match("\n%s*ERROR") then
		failure = detail_src:sub(1, 200)
	elseif combined:find("error encoding to PDU", 1, true) then
		failure = detail_src:sub(1, 200)
	elseif combined:find("sms message too long", 1, true) and sent_parts == 0 then
		failure = detail_src:sub(1, 200)
	end

	if failure ~= "" then
		return false, failure, sent_parts, sent_parts > 0
	end
	if res.returncode == 0 and sent_parts > 0 then
		return true, "", sent_parts, false
	end
	local detail = detail_src ~= "" and detail_src:sub(1, 200) or "unknown sms_tool failure"
	return false, detail, sent_parts, sent_parts > 0
end

function M.send_forward_text(port, target, text, caps)
	caps = caps or modem.sms_tool_caps()
	if caps.multipart_ucs2 then
		local ok, detail, parts = M.run_send(port, target, text, 60, caps)
		if ok then
			return true, "", parts
		end
		return false, detail, parts
	end
	-- Legacy sms_tool: GSM-7 only, no concatenation
	if not encoding.is_gsm7_text(text) then
		return false, "Installed sms_tool does not support UCS-2 Unicode sending (please upgrade sms-tool)", 0
	end
	local chunks = encoding.split_gsm7_chunks(text, 160)
	local sent = 0
	for idx, chunk in ipairs(chunks) do
		local ok, detail = M.run_send(port, target, chunk, 60, caps)
		if ok then
			sent = sent + 1
		else
			return false, "Part " .. tostring(idx) .. "/" .. tostring(#chunks) .. " failed: " .. tostring(detail), sent
		end
	end
	return true, "", sent
end

function M.messages_pending(msgs, settings, now)
	local pending = {}
	for _, msg in ipairs(msgs or {}) do
		local fwd = msg.fwd
		if type(fwd) == "table" then
			local state = fwd.state
			if state == "pending" then
				pending[#pending + 1] = msg
			elseif state == "retry" and config.as_epoch(fwd.next_try, 0) <= now then
				pending[#pending + 1] = msg
			elseif state == "dryrun" and not settings.dry_run then
				pending[#pending + 1] = msg
			end
		end
	end
	return pending
end

function M.parse_msg_ts(msg, fallback)
	local raw = trim((msg.timestamp_full and msg.timestamp_full ~= "") and msg.timestamp_full or msg.timestamp)
	if raw ~= "" then
		local y, mo, d, h, mi, s = raw:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[ T](%d%d):(%d%d):?(%d*)")
		if y then
			local t = os.time({
				year = tonumber(y),
				month = tonumber(mo),
				day = tonumber(d),
				hour = tonumber(h),
				min = tonumber(mi),
				sec = tonumber(s) or 0,
			})
			if t then
				return t
			end
		end
	end
	return config.as_epoch(msg.fwd and msg.fwd.created, fallback)
end

function M.build_forward_jobs(cid, msgs, meta, settings, now)
	local pending = M.messages_pending(msgs, settings, now)
	table.sort(pending, function(a, b)
		local ta = M.parse_msg_ts(a, now)
		local tb = M.parse_msg_ts(b, now)
		if ta ~= tb then return ta < tb end
		return config.as_int(a.index, 0) < config.as_int(b.index, 0)
	end)

	local window_sec = 900
	local open_groups = {}
	local multi_groups = {}
	local jobs = {}

	for _, msg in ipairs(pending) do
		local total = config.as_int(msg.total, 0)
		local part = config.as_int(msg.part, 0)
		local reference = msg.reference
		if total > 1 and part >= 1 and reference ~= nil then
			local key = tostring(msg.sender or "") .. "\31" .. tostring(reference) .. "\31" .. tostring(total)
			local msg_ts = M.parse_msg_ts(msg, now)
			local cand = open_groups[key]
			if cand and (msg_ts - cand.last_ts <= window_sec) and not cand.parts_seen[part] then
				cand.msgs[#cand.msgs + 1] = msg
				cand.parts_seen[part] = true
				cand.parts_count = cand.parts_count + 1
				if msg_ts > cand.last_ts then
					cand.last_ts = msg_ts
				end
			else
				local grp = {
					msgs = { msg },
					parts_seen = { [part] = true },
					parts_count = 1,
					last_ts = msg_ts,
					total = total,
				}
				multi_groups[#multi_groups + 1] = grp
				open_groups[key] = grp
			end
		else
			jobs[#jobs + 1] = {
				cid = cid,
				msgs = { msg },
				meta = meta,
				sender = tostring(msg.sender or ""),
				content = tostring(msg.content or ""),
				time = tostring((msg.timestamp_full and msg.timestamp_full ~= "") and msg.timestamp_full or (msg.timestamp or "")),
				created = config.as_epoch(msg.fwd and msg.fwd.created, now),
				complete = true,
				got_parts = 1,
				total_parts = 1,
			}
		end
	end

	for _, grp in ipairs(multi_groups) do
		local parts = grp.msgs
		table.sort(parts, function(a, b)
			local pa = config.as_int(a.part, 0)
			local pb = config.as_int(b.part, 0)
			if pa ~= pb then return pa < pb end
			return config.as_int(a.index, 0) < config.as_int(b.index, 0)
		end)
		local total = grp.total
		local got_count = grp.parts_count
		local created = config.as_epoch(parts[1].fwd and parts[1].fwd.created, now)
		for i = 2, #parts do
			local c = config.as_epoch(parts[i].fwd and parts[i].fwd.created, now)
			if c < created then created = c end
		end
		local complete = (total > 0 and got_count >= total)
		if complete or (now - created >= settings.merge_wait) then
			local texts = {}
			for _, m in ipairs(parts) do
				texts[#texts + 1] = tostring(m.content or "")
			end
			jobs[#jobs + 1] = {
				cid = cid,
				msgs = parts,
				meta = meta,
				sender = tostring(parts[1].sender or ""),
				content = table.concat(texts),
				time = tostring((parts[1].timestamp_full and parts[1].timestamp_full ~= "") and parts[1].timestamp_full or (parts[1].timestamp or "")),
				created = created,
				complete = complete,
				got_parts = got_count,
				total_parts = total,
			}
		end
	end

	table.sort(jobs, function(a, b)
		if a.created ~= b.created then
			return a.created < b.created
		end
		local ia = (a.msgs[1] and config.as_int(a.msgs[1].index, 0)) or 0
		local ib = (b.msgs[1] and config.as_int(b.msgs[1].index, 0)) or 0
		return ia < ib
	end)
	return jobs
end

function M.set_job_state(job, state, fields)
	for _, msg in ipairs(job.msgs or {}) do
		if type(msg.fwd) ~= "table" then
			msg.fwd = {}
		end
		msg.fwd.state = state
		if type(fields) == "table" then
			for k, v in pairs(fields) do
				msg.fwd[k] = v
			end
		end
	end
end

function M.recover_forward_inflight(idx, timeout)
	timeout = timeout or 300
	local now = config.now_ts()
	for _, cid in ipairs(storage.resolve_target_cards(idx, "all")) do
		local card = storage.load_card_store(cid)
		local changed = false
		for _, msg in ipairs(card.msg) do
			local fwd = msg.fwd
			if type(fwd) == "table" and fwd.state == "inflight"
				and (now - config.as_epoch(fwd.started, 0) > timeout)
			then
				fwd.state = "failed"
				fwd.error = "interrupted"
				changed = true
			end
		end
		if changed then
			storage.save_card_store(cid, card)
		end
	end
end

function M.forward_pending_counts()
	local idx = storage.ensure_v2_index()
	local counts = { pending = 0, failed = 0, sent = 0, skipped = 0 }
	for _, cid in ipairs(storage.resolve_target_cards(idx, "all")) do
		local card = storage.load_card_store(cid)
		for _, msg in ipairs(card.msg) do
			local fwd = msg.fwd
			if type(fwd) == "table" then
				local state = fwd.state
				if counts[state] ~= nil then
					counts[state] = counts[state] + 1
				elseif state == "retry" or state == "inflight" or state == "dryrun" then
					counts.pending = counts.pending + 1
				end
			end
		end
	end
	return counts
end

function M.process_forward_queue(opts)
	opts = opts or {}
	local summary = {
		forwarded = 0,
		failed = 0,
		skipped = 0,
		pending = 0,
		dry_run = 0,
		errors = json.array({}),
	}
	local settings = opts.settings or M.get_forward_settings()
	local rules = opts.rules ~= nil and opts.rules or M.load_forward_rules()
	local dry_run = opts.dry_run == true
	local limit = opts.limit
	local retry_failed = opts.retry_failed == true
	local card_filter = opts.card_filter or ""

	if not settings.enable and not retry_failed then
		summary.pending = M.forward_pending_counts().pending
		return summary
	end
	if not config.is_storage_path_ready() then
		summary.errors[#summary.errors + 1] = "store not ready"
		return summary
	end
	local port = settings.sendport
	if not fs.access(port) then
		summary.errors[#summary.errors + 1] = "send port missing: " .. tostring(port)
		return summary
	end

	local idx = storage.ensure_v2_index()
	M.recover_forward_inflight(idx)
	if retry_failed then
		local retry_ids = card_filter ~= ""
			and storage.resolve_target_cards(idx, card_filter)
			or storage.resolve_target_cards(idx, "all")
		for _, cid in ipairs(retry_ids) do
			local card = storage.load_card_store(cid)
			local changed = false
			for _, msg in ipairs(card.msg) do
				local fwd = msg.fwd
				if type(fwd) == "table" and fwd.state == "failed" then
					fwd.state = "pending"
					fwd.attempts = 0
					fwd.error = ""
					changed = true
				end
			end
			if changed then
				storage.save_card_store(cid, card)
			end
		end
		if not settings.enable then
			summary.pending = M.forward_pending_counts().pending
			return summary
		end
	end

	local state = M.load_forward_state()
	local aliases = storage.load_aliases()
	local caps = modem.get_cached_sms_tool_caps(state)
	local scope_ids = card_filter ~= ""
		and storage.resolve_target_cards(idx, card_filter)
		or storage.resolve_target_cards(idx, settings.scope)
	local now = config.now_ts()
	local max_jobs = (limit ~= nil) and limit or settings.max_per_run
	local processed = 0

	for _, cid in ipairs(scope_ids) do
		if processed >= max_jobs then
			break
		end
		local card = storage.load_card_store(cid)
		local meta = (idx.cards and idx.cards[cid]) or { card_id = cid }
		local jobs = M.build_forward_jobs(cid, card.msg, meta, settings, now)
		if #jobs > 0 then
			local changed = false
			for _, job in ipairs(jobs) do
				now = config.now_ts()
				if processed >= max_jobs then
					break
				end

				local skip = false
				local rule = M.find_forward_rule(rules, cid, meta)
				local dial_target = ""
				if not rule or not rule.enabled then
					M.set_job_state(job, "skipped", { error = "no_rule" })
					summary.skipped = summary.skipped + 1
					changed = true
					skip = true
				else
					dial_target = M.resolve_dial_target(rule.target, settings)
					if dial_target == "" then
						M.set_job_state(job, "skipped", { error = "no_rule" })
						summary.skipped = summary.skipped + 1
						changed = true
						skip = true
					end
				end

				if not skip then
					local blocked = M.sender_filtered(job.sender, settings)
					if blocked ~= "" then
						M.set_job_state(job, "skipped", { error = blocked })
						summary.skipped = summary.skipped + 1
						changed = true
						skip = true
					end
				end

				if not skip then
					local numbers = M.self_numbers(settings, rule, meta)
					if M.is_self_sender(job.sender, numbers) then
						M.set_job_state(job, "skipped", { error = "loop" })
						summary.skipped = summary.skipped + 1
						changed = true
						skip = true
					end
				end

				if not skip and M.history_hit(state, dial_target, job.content, 900) then
					M.set_job_state(job, "skipped", { error = "loop" })
					summary.skipped = summary.skipped + 1
					changed = true
					skip = true
				end

				local text
				if not skip then
					if settings.use_template == false then
						text = tostring(job.content or "")
					else
						text = M.render_forward_text(settings.template, job, rule, meta, aliases)
					end
					if settings.long_mode == "skip" then
						local probe, cut = encoding.truncate_for_single_sms(text)
						if cut then
							M.set_job_state(job, "skipped", { error = "too_long" })
							summary.skipped = summary.skipped + 1
							changed = true
							skip = true
						else
							text = probe
						end
					elseif settings.long_mode == "split" then
						text = encoding.truncate_for_max_parts(text, settings.max_parts or 6)
					else
						text = encoding.truncate_for_single_sms(text)
					end
				end

				if not skip then
					-- Rate limiting
					local win = json.array({})
					for _, t in ipairs(state.rate_window or {}) do
						if now - config.as_epoch(t, 0) < 3600 then
							win[#win + 1] = t
						end
					end
					state.rate_window = win
					if settings.max_per_hour > 0 and #win >= settings.max_per_hour then
						summary.errors[#summary.errors + 1] = "hourly limit reached"
						break
					end
					local min_iv = settings.min_interval
					local elapsed = now - config.as_epoch(state.last_sent_ts, 0)
					if min_iv > 0 and elapsed < min_iv then
						local wait_s = min_iv - elapsed
						if wait_s <= 10 then
							if not (dry_run or settings.dry_run) then
								config.sleep(wait_s)
								now = config.now_ts()
							end
						else
							summary.errors[#summary.errors + 1] = "min interval not reached"
							break
						end
					end

					local masked_to = encoding.mask_phone(dial_target)
					local masked_from = encoding.mask_phone(job.sender)
					if dry_run or settings.dry_run then
						config.log_syslog("forward dry-run: card=" .. cid .. " to=" .. masked_to
							.. " chars=" .. tostring(#encoding.utf8_chars(text)) .. " from=" .. masked_from)
						summary.dry_run = summary.dry_run + 1
						M.set_job_state(job, "dryrun", {
							error = "dry_run",
							target = dial_target,
							hash = encoding.state_hash(dial_target .. "|" .. text),
							incomplete = not (job.complete == true),
						})
						processed = processed + 1
						changed = true
					else
						local max_att = 0
						for _, m in ipairs(job.msgs) do
							local a = config.as_int(m.fwd and m.fwd.attempts, 0)
							if a > max_att then max_att = a end
						end
						local attempts = max_att + 1
						M.set_job_state(job, "inflight", {
							started = now,
							attempts = attempts,
							target = dial_target,
						})
						storage.save_card_store(cid, card)
						changed = false
						local ok, detail, parts = M.send_forward_text(port, dial_target, text, caps)
						parts = parts or 0
						if ok then
							local done_ts = config.now_ts()
							local incomplete = not (job.complete == true)
							local incomplete_note = incomplete
								and ("incomplete " .. tostring(job.got_parts or #job.msgs) .. "/" .. tostring(job.total_parts or 0))
								or ""
							M.set_job_state(job, "sent", {
								sent_ts = done_ts,
								target = dial_target,
								attempts = attempts,
								parts = parts,
								hash = encoding.state_hash(dial_target .. "|" .. text),
								error = incomplete_note,
								incomplete = incomplete,
							})
							state.counters.sent = config.as_int(state.counters.sent, 0) + 1
							state.last_sent_ts = done_ts
							state.rate_window[#state.rate_window + 1] = done_ts
							state.history[#state.history + 1] = {
								hash = encoding.state_hash(dial_target .. "|" .. text),
								text_hash = encoding.state_hash(text),
								to = dial_target,
								ts = done_ts,
							}
							summary.forwarded = summary.forwarded + 1
							config.log_syslog("forwarded SMS: card=" .. cid .. " to=" .. masked_to
								.. " parts=" .. tostring(parts) .. " from=" .. masked_from
								.. (incomplete_note ~= "" and (" (" .. incomplete_note .. ")") or ""))
						else
							state.last_error = detail or ""
							if parts > 0 or attempts >= math.max(1, settings.retry_max) then
								M.set_job_state(job, "failed", {
									attempts = attempts,
									error = detail,
									target = dial_target,
								})
								state.counters.failed = config.as_int(state.counters.failed, 0) + 1
								summary.failed = summary.failed + 1
								config.log_syslog("forward failed: card=" .. cid .. " to=" .. masked_to
									.. " attempts=" .. tostring(attempts) .. " parts=" .. tostring(parts)
									.. " error=" .. tostring(detail))
							else
								local backoff = settings.retry_backoff * (2 ^ math.max(0, attempts - 1))
								M.set_job_state(job, "retry", {
									attempts = attempts,
									next_try = config.now_ts() + math.min(backoff, 86400),
									error = detail,
									target = dial_target,
								})
								summary.errors[#summary.errors + 1] = detail
								config.log_syslog("forward retry scheduled: card=" .. cid .. " to=" .. masked_to
									.. " attempt=" .. tostring(attempts) .. " error=" .. tostring(detail))
							end
						end
						processed = processed + 1
						changed = true
					end
				end
			end
			if changed then
				storage.save_card_store(cid, card)
			end
		end
	end

	summary.pending = M.forward_pending_counts().pending
	M.save_forward_state(state)
	return summary
end

function M.forward_status_text()
	local settings = M.get_forward_settings()
	local counts = M.forward_pending_counts()
	local state = M.load_forward_state()
	local caps = modem.get_cached_sms_tool_caps(state)
	local caps_text = caps.multipart_ucs2 and "UCS-2+multipart" or "legacy GSM-7 only"
	local last_error = tostring(state.last_error or ""):gsub("\n", " "):sub(1, 120)
	local last_sent = tonumber(state.last_sent_ts) or 0
	local last_sent_text = last_sent > 0 and os.date("%Y-%m-%d %H:%M:%S", last_sent) or "-"
	return string.format(
		"enable=%s scope=%s template=%s prefix=%s rules=%d pending=%d failed=%d sent=%d skipped=%d last_sent=%s last_error=%s caps=%s",
		settings.enable and "1" or "0",
		settings.scope,
		settings.use_template and "1" or "0",
		(settings.add_prefix and settings.prefix_number ~= "") and settings.prefix_number or "-",
		#M.load_forward_rules(),
		counts.pending,
		counts.failed,
		counts.sent,
		counts.skipped,
		last_sent_text,
		last_error ~= "" and last_error or "-",
		caps_text
	)
end

return M
