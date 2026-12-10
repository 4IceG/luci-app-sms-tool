-- Modem-to-local SMS sync orchestrator and multi-SIM card overview builder.

local fs = require("nixio.fs")
local config = require("sms_store.config")
local forward = require("sms_store.forward")
local modem = require("sms_store.modem")
local storage = require("sms_store.storage")
local json = require("sms_store.json")

local M = {}

function M.sync_from_modem(opts)
	opts = opts or {}
	local quiet = opts.quiet == true
	local force_card_probe = opts.force_card_probe == true
	local enable_forward = (opts.enable_forward ~= false)
	local dispatch_forward = (opts.dispatch_forward ~= false)

	local port = config.get_read_port()
	local summary = {
		card_id = "",
		added = 0,
		deleted = 0,
		skipped_port = false,
		skipped_storage = false,
		forwarded = 0,
		forward_failed = 0,
		forward_pending = 0,
		errors = json.array({}),
	}
	if not config.is_storage_path_ready() then
		summary.skipped_storage = true
		config.log_syslog("Store dir " .. config.STORE_DIR .. " is not ready (mount missing); SMS kept in modem memory")
		if not quiet then
			print(json.encode(summary))
		end
		return summary
	end

	local idx = storage.ensure_v2_index()
	summary.card_id = idx.current_card or ""
	if not fs.access(port) then
		summary.skipped_port = true
		if not quiet then
			print(json.encode(summary))
		end
		return summary
	end

	local card_id = modem.detect_and_update_current_card(idx, port, force_card_probe)
	if not card_id or card_id == "" then
		card_id = "default"
		idx.current_card = card_id
		idx.cards = json.object(idx.cards or {})
		if not idx.cards[card_id] then
			idx.cards[card_id] = {
				card_id = card_id,
				iccid = "",
				imsi = "",
				cnum = "",
				apn = "",
				carrier = "",
				last_seen = config.now_str(),
				last_probe_ts = 0,
			}
		end
		storage.save_index(idx)
	end
	summary.card_id = card_id

	local fw_settings = nil
	local fw_rules = {}
	local fw_rule = nil
	local fw_self_numbers = {}
	if enable_forward then
		local ok, err = pcall(function()
			local fw_types, fw_values = config.uci_dump()
			fw_settings = forward.get_forward_settings(fw_values)
			fw_rules = forward.load_forward_rules(fw_types, fw_values)
			if fw_settings.enable then
				local meta = (idx.cards and idx.cards[card_id]) or { card_id = card_id }
				fw_rule = forward.find_forward_rule(fw_rules, card_id, meta)
				fw_self_numbers = forward.self_numbers(fw_settings, fw_rule or {}, meta)
			end
		end)
		if not ok then
			summary.errors[#summary.errors + 1] = "forward setup: " .. tostring(err)
		end
	end

	local card_data = storage.load_card_store(card_id)
	local existing_fps = {}
	for _, item in ipairs(card_data.msg) do
		existing_fps[storage.make_fingerprint(item)] = true
	end
	local modified = false

	for _, target_storage in ipairs({ "ME", "SM" }) do
		local st_res = modem.run_sms_tool({ "-d", port, "-s", target_storage, "status" }, 10)
		local stype, used = modem.parse_storage_status(st_res.stdout)
		if not stype then
			summary.errors[#summary.errors + 1] = "status " .. target_storage .. " failed"
		elseif used > 0 then
			local recv_res = modem.run_sms_tool(
				{ "-d", port, "-s", target_storage, "-f", "%Y-%m-%d %H:%M:%S", "-j", "recv" },
				30
			)
			local raw = tostring(recv_res.stdout or ""):gsub("^%s+", ""):gsub("%s+$", "")
			if raw == "" then
				summary.errors[#summary.errors + 1] = "recv " .. target_storage .. " empty output"
			else
				local payload = json.decode(raw)
				if type(payload) ~= "table" then
					summary.errors[#summary.errors + 1] = "recv " .. target_storage .. " invalid json"
					config.log_syslog("Invalid JSON from sms_tool -s " .. target_storage)
				elseif type(payload.msg) ~= "table" then
					summary.errors[#summary.errors + 1] = "recv " .. target_storage .. " missing msg list"
				else
					local fetched_set = {}
					local fetched_list = {}
					for _, m in ipairs(payload.msg) do
						if type(m) == "table" then
							if type(m.index) == "number" then
								local mi = math.floor(m.index)
								if not fetched_set[mi] then
									fetched_set[mi] = true
									fetched_list[#fetched_list + 1] = mi
								end
							end
							local ts_full = tostring(m.timestamp or "")
							local ts_short = #ts_full >= 16 and ts_full:sub(1, 16) or ts_full
							local content_val = tostring(m.content or "")
							if content_val == "" and m.error and tostring(m.error) ~= "" then
								content_val = "[" .. tostring(m.error) .. "]"
							end
							local entry = {
								index = idx.next_id,
								card_id = card_id,
								sender = tostring(m.sender or ""),
								timestamp = ts_short,
								timestamp_full = ts_full,
								content = content_val,
							}
							if m.reference ~= nil then entry.reference = m.reference end
							if m.part ~= nil then entry.part = m.part end
							if m.total ~= nil then entry.total = m.total end

							local fp = storage.make_fingerprint(entry)
							if not existing_fps[fp] then
								card_data.msg[#card_data.msg + 1] = entry
								idx.next_id = idx.next_id + 1
								existing_fps[fp] = true
								summary.added = summary.added + 1
								modified = true
								if fw_settings
									and fw_settings.enable
									and fw_rule
									and fw_rule.enabled
									and forward.sender_filtered(entry.sender, fw_settings) == ""
									and not forward.is_self_sender(entry.sender, fw_self_numbers)
								then
									entry.fwd = {
										state = "pending",
										created = config.now_ts(),
										attempts = 0,
									}
								end
							end
						end
					end

					-- Persist card file + global next_id BEFORE deleting from modem
					if modified then
						storage.save_card_store(card_id, card_data)
						storage.save_index(idx)
						modified = false
					end

					if #fetched_list > 0 then
						table.sort(fetched_list)
						modem.run_sms_tool({ "-d", port, "-s", target_storage, "status" }, 10)
						for _, m_idx in ipairs(fetched_list) do
							local del_res = modem.run_sms_tool({ "-d", port, "delete", tostring(m_idx) }, 10)
							local combined = (del_res.stdout or "") .. (del_res.stderr or "")
							if del_res.returncode == 0 and not combined:find("Error", 1, true) then
								summary.deleted = summary.deleted + 1
							else
								summary.errors[#summary.errors + 1] = "delete " .. target_storage .. ":" .. tostring(m_idx) .. " failed"
							end
						end
					end
				end
			end
		end
	end

	local me_ok, me_err = pcall(modem.ensure_modem_receive_me, port)
	if not me_ok then
		summary.errors[#summary.errors + 1] = "ensure_me: " .. tostring(me_err)
	end

	if enable_forward and dispatch_forward and fw_settings and fw_settings.enable then
		local fok, fwd_or_err = pcall(forward.process_forward_queue, {
			settings = fw_settings,
			rules = fw_rules,
		})
		if fok and type(fwd_or_err) == "table" then
			summary.forwarded = fwd_or_err.forwarded or 0
			summary.forward_failed = fwd_or_err.failed or 0
			summary.forward_pending = fwd_or_err.pending or 0
			for _, err in ipairs(fwd_or_err.errors or {}) do
				summary.errors[#summary.errors + 1] = "forward: " .. tostring(err)
			end
		else
			summary.errors[#summary.errors + 1] = "forward: " .. tostring(fwd_or_err)
		end
	end

	if summary.added > 0 or summary.deleted > 0 or summary.forwarded > 0 then
		config.log_syslog(string.format(
			"Synced SMS to cards/%s.json: added=%d, deleted_from_modem=%d, forwarded=%d, card_total=%d",
			card_id, summary.added, summary.deleted, summary.forwarded, #card_data.msg
		))
	end
	if not quiet then
		print(json.encode(summary))
	end
	return summary
end

function M.build_cards_info(idx)
	local aliases = storage.load_aliases()
	local cur_id = idx.current_card or ""
	local forward_rules = forward.load_forward_rules()
	local cards_list = json.array({})
	local total_count = 0

	local all_ids = storage.resolve_target_cards(idx, "all")
	for _, cid in ipairs(all_ids) do
		local meta = (idx.cards and idx.cards[cid]) or { card_id = cid }
		local cstore = storage.load_card_store(cid)
		local cnt = #cstore.msg
		if not (cid == "legacy" and cnt == 0) then
			total_count = total_count + cnt
			local full_label, badge = storage.format_card_labels(cid, meta, aliases)
			local rule = forward.find_forward_rule(forward_rules, cid, meta)
			local fwd_counts = { pending = 0, failed = 0, sent = 0, skipped = 0 }
			for _, msg in ipairs(cstore.msg) do
				local fwd = msg.fwd
				if type(fwd) == "table" then
					local state = fwd.state
					if state == "retry" or state == "inflight" or state == "dryrun" then
						fwd_counts.pending = fwd_counts.pending + 1
					elseif fwd_counts[state] ~= nil then
						fwd_counts[state] = fwd_counts[state] + 1
					end
				end
			end
			cards_list[#cards_list + 1] = {
				card_id = cid,
				label = full_label,
				badge = badge,
				count = cnt,
				is_current = (cid == cur_id),
				iccid = meta.iccid or "",
				imsi = meta.imsi or "",
				cnum = meta.cnum or "",
				apn = meta.apn or "",
				carrier = meta.carrier or "",
				file = storage.card_file_path(cid),
				forward = {
					target = (rule and rule.target) or "",
					enabled = (rule ~= nil and rule.enabled == true),
					pending = fwd_counts.pending,
					failed = fwd_counts.failed,
					sent = fwd_counts.sent,
					skipped = fwd_counts.skipped,
				},
			}
		end
	end

	table.sort(cards_list, function(a, b)
		local ra = a.is_current and 0 or (a.card_id == "legacy" and 2 or 1)
		local rb = b.is_current and 0 or (b.card_id == "legacy" and 2 or 1)
		if ra ~= rb then return ra < rb end
		return a.card_id < b.card_id
	end)

	return {
		current_card = cur_id,
		key_mode = config.get_card_key_mode(),
		default_view = config.get_default_card_view(),
		store_dir = config.STORE_DIR,
		storage_ready = config.is_storage_path_ready(),
		total_count = total_count,
		cards = cards_list,
	}
end

return M
