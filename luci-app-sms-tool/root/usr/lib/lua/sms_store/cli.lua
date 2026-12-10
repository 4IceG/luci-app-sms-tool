-- CLI subcommand handlers and argument parser for sms_local_store.

local fs = require("nixio.fs")
local config = require("sms_store.config")
local forward = require("sms_store.forward")
local json = require("sms_store.json")
local migrate = require("sms_store.migrate")
local modem = require("sms_store.modem")
local storage = require("sms_store.storage")
local sync = require("sms_store.sync")

local M = {}

local function clean_error(err)
	-- Strip Lua file:line prefix from error() strings for clean user-facing messages
	return tostring(err or ""):gsub("^[^:]+:%d+:%s*", "")
end

function M.cmd_forward(args)
	local fd = config.acquire_lock(true, 2.0)
	local ok, rc_or_err = pcall(function()
		if args.status then
			if args.json then
				local state = forward.load_forward_state()
				local info = {
					status = forward.forward_status_text(),
					pending = forward.forward_pending_counts(),
					caps = modem.get_cached_sms_tool_caps(state),
					rules = forward.load_forward_rules(),
				}
				print(config.format_safe_json(info))
			else
				print(forward.forward_status_text())
			end
			return 0
		end
		if not fd then
			print(config.format_safe_json({
				busy = true,
				forwarded = 0,
				failed = 0,
				skipped = 0,
				pending = 0,
				dry_run = 0,
				errors = json.array({ "store locked" }),
			}))
			return 0
		end
		local summary = forward.process_forward_queue({
			dry_run = args.dry_run,
			limit = args.limit,
			retry_failed = args.retry_failed,
			card_filter = args.card or "",
		})
		print(config.format_safe_json(summary))
		return 0
	end)
	config.release_lock(fd)
	if not ok then
		io.stderr:write("forward error: " .. clean_error(rc_or_err) .. "\n")
		return 1
	end
	return rc_or_err
end

function M.cmd_migrate(args)
	if not args.from_dir or args.from_dir == "" or not args.to_dir or args.to_dir == "" then
		print(config.format_safe_json({ ok = false, error = "--from and --to are required" }))
		return 1
	end
	local fd = config.acquire_lock(false)
	local ok, result_or_err = pcall(migrate.migrate_store, args.from_dir, args.to_dir, args.set_uci)
	config.release_lock(fd)
	if not ok then
		local msg = clean_error(result_or_err)
		print(config.format_safe_json({ ok = false, error = msg }))
		config.log_syslog("Store migration " .. tostring(args.from_dir) .. " -> " .. tostring(args.to_dir) .. " failed: " .. msg)
		return 1
	end
	print(config.format_safe_json(result_or_err))
	config.log_syslog("Store migration " .. tostring(result_or_err.from) .. " -> " .. tostring(result_or_err.to)
		.. ": " .. tostring(result_or_err.message or ""))
	return 0
end

function M.cmd_sync(args)
	local fd = config.acquire_lock(args.nonblock == true, args.nonblock and 2.0 or 0.0)
	if not fd then
		if not args.quiet then
			print(json.encode({ busy = true }))
		end
		return 0
	end
	local ok, err = pcall(sync.sync_from_modem, {
		quiet = args.quiet == true,
		force_card_probe = args.refresh_card == true,
		enable_forward = not (args.no_forward == true),
	})
	config.release_lock(fd)
	if not ok then
		io.stderr:write("sync error: " .. clean_error(err) .. "\n")
		return 1
	end
	return 0
end

function M.cmd_cards(args)
	local fd = config.acquire_lock(true, 2.0)
	local ok, info_or_err = pcall(function()
		local idx = storage.ensure_v2_index()
		if fd then
			local port = config.get_read_port()
			if fs.access(port) then
				pcall(modem.detect_and_update_current_card, idx, port, args.refresh == true)
			end
		end
		return sync.build_cards_info(idx)
	end)
	config.release_lock(fd)
	if not ok then
		io.stderr:write("cards error: " .. clean_error(info_or_err) .. "\n")
		return 1
	end
	print(config.format_safe_json(info_or_err))
	return 0
end

function M.cmd_recv(args)
	local fd = config.acquire_lock(true, 2.0)
	local ok, out_or_err = pcall(function()
		if fd and args.sync then
			local sok, serr = pcall(sync.sync_from_modem, {
				quiet = true,
				enable_forward = true,
				dispatch_forward = false,
			})
			if not sok then
				config.log_syslog("On-demand sync error: " .. clean_error(serr))
			end
		end
		local idx = storage.ensure_v2_index()
		local aliases = storage.load_aliases()
		local target_ids = storage.resolve_target_cards(idx, args.card)
		local out_msgs = json.array({})
		for _, cid in ipairs(target_ids) do
			local meta = (idx.cards and idx.cards[cid]) or { card_id = cid }
			local _full, badge = storage.format_card_labels(cid, meta, aliases)
			local cstore = storage.load_card_store(cid)
			for _, m in ipairs(cstore.msg) do
				local item = {
					index = m.index or 0,
					card_id = cid,
					card_badge = badge,
					sender = m.sender or "",
					timestamp = m.timestamp or "",
					content = m.content or "",
				}
				if m.timestamp_full and m.timestamp_full ~= "" then
					item.timestamp_full = m.timestamp_full
				end
				if m.reference ~= nil then item.reference = m.reference end
				if m.part ~= nil then item.part = m.part end
				if m.total ~= nil then item.total = m.total end
				if args.with_fwd and type(m.fwd) == "table" then
					item.fwd_state = m.fwd.state or ""
					if m.fwd.error and m.fwd.error ~= "" then
						item.fwd_error = m.fwd.error
					end
				end
				out_msgs[#out_msgs + 1] = item
			end
		end
		return { msg = out_msgs }
	end)
	config.release_lock(fd)
	if not ok then
		io.stderr:write("recv error: " .. clean_error(out_or_err) .. "\n")
		return 1
	end
	print(config.format_safe_json(out_or_err))
	return 0
end

function M.cmd_status(args)
	local fd = config.acquire_lock(true, 1.0)
	local ok, used_or_err = pcall(function()
		local idx = storage.ensure_v2_index()
		local target_ids = storage.resolve_target_cards(idx, args.card)
		local used = 0
		for _, cid in ipairs(target_ids) do
			used = used + #storage.load_card_store(cid).msg
		end
		return used
	end)
	config.release_lock(fd)
	if not ok then
		io.stderr:write("status error: " .. clean_error(used_or_err) .. "\n")
		return 1
	end
	local used = used_or_err
	local total = math.max(config.DEFAULT_MAX_CAPACITY, used)
	if args.json then
		print(json.encode({ use = used, all = total }))
	else
		print(string.format("Storage type: LO, used: %d, total: %d", used, total))
	end
	return 0
end

function M.cmd_count(args)
	local fd = config.acquire_lock(true, 1.0)
	local ok, used_or_err = pcall(function()
		local idx = storage.ensure_v2_index()
		local target_ids = storage.resolve_target_cards(idx, (args.card and args.card ~= "") and args.card or "all")
		local used = 0
		for _, cid in ipairs(target_ids) do
			used = used + #storage.load_card_store(cid).msg
		end
		return used
	end)
	config.release_lock(fd)
	if not ok then
		io.stderr:write("count error: " .. clean_error(used_or_err) .. "\n")
		return 1
	end
	print(used_or_err)
	return 0
end

function M.cmd_delete(args)
	local fd = config.acquire_lock(false)
	local ok, err = pcall(function()
		if not config.is_storage_path_ready() then
			config.log_syslog("Store dir " .. config.STORE_DIR .. " is not ready (mount missing); delete skipped")
			print("Store dir not ready, nothing deleted")
			return
		end
		local idx = storage.ensure_v2_index()
		local total_removed = 0
		local cancelled_fwd = 0
		local pending_states = { pending = true, retry = true, inflight = true }
		local targets = args.targets or {}

		if #targets == 1 and tostring(targets[1]):lower() == "all" then
			local card_scope = (args.card and args.card ~= "") and args.card or config.get_default_card_view()
			local target_ids = storage.resolve_target_cards(idx, card_scope)
			for _, cid in ipairs(target_ids) do
				local cstore = storage.load_card_store(cid)
				local before = #cstore.msg
				if before > 0 then
					for _, m in ipairs(cstore.msg) do
						if type(m.fwd) == "table" and pending_states[m.fwd.state] then
							cancelled_fwd = cancelled_fwd + 1
						end
					end
					cstore.msg = json.array({})
					storage.save_card_store(cid, cstore)
					total_removed = total_removed + before
				end
			end
			local suffix = cancelled_fwd > 0 and (", cancelled_pending_forwards=" .. tostring(cancelled_fwd)) or ""
			config.log_syslog("Deleted all (" .. tostring(total_removed) .. ") local SMS for scope=" .. card_scope .. suffix)
		else
			local to_del = {}
			for _, t in ipairs(targets) do
				for num in tostring(t):gmatch("%d+") do
					to_del[tonumber(num)] = true
				end
			end
			local scan_ids = storage.resolve_target_cards(idx, (args.card and args.card ~= "") and args.card or "all")
			for _, cid in ipairs(scan_ids) do
				local cstore = storage.load_card_store(cid)
				if #cstore.msg > 0 then
					local new_msgs = json.array({})
					local removed = 0
					for _, m in ipairs(cstore.msg) do
						if to_del[m.index] then
							removed = removed + 1
							if type(m.fwd) == "table" and pending_states[m.fwd.state] then
								cancelled_fwd = cancelled_fwd + 1
							end
						else
							new_msgs[#new_msgs + 1] = m
						end
					end
					if removed > 0 then
						cstore.msg = new_msgs
						storage.save_card_store(cid, cstore)
						total_removed = total_removed + removed
					end
				end
			end
			local suffix = cancelled_fwd > 0 and (", cancelled_pending_forwards=" .. tostring(cancelled_fwd)) or ""
			config.log_syslog("Deleted " .. tostring(total_removed) .. " local SMS by id" .. suffix)
		end

		if cancelled_fwd > 0 then
			print(string.format("Deleted %d messages (cancelled %d pending forwards)", total_removed, cancelled_fwd))
		else
			print(string.format("Deleted %d messages", total_removed))
		end
	end)
	config.release_lock(fd)
	if not ok then
		io.stderr:write("delete error: " .. clean_error(err) .. "\n")
		return 1
	end
	return 0
end

local USAGE = [[
Usage: sms_local_store [--store-dir DIR] <command> [options]

Commands:
  sync     [--nonblock] [--quiet] [--refresh-card] [--no-forward]
  cards    [--refresh]
  recv     [--sync] [--card FILTER] [--with-fwd]
  status   [--card FILTER] [--json]
  count    [--card FILTER]
  delete   [--card FILTER] <index...|all>
  migrate  --from DIR --to DIR [--set-uci]
  forward  [--status] [--json] [--dry-run] [--limit N] [--retry-failed] [--card ID]
]]

function M.parse_args(argv)
	local args = { targets = {} }
	local i = 1
	local n = #argv
	while i <= n do
		local tok = argv[i]
		if tok == "-h" or tok == "--help" then
			args.help = true
			return args
		elseif tok == "--store-dir" and i < n then
			i = i + 1
			args.store_dir = argv[i]
		elseif tok:sub(1, 12) == "--store-dir=" then
			args.store_dir = tok:sub(13)
		elseif not args.cmd and tok:sub(1, 1) ~= "-" then
			args.cmd = tok
		elseif tok == "--nonblock" then
			args.nonblock = true
		elseif tok == "--quiet" then
			args.quiet = true
		elseif tok == "--refresh-card" then
			args.refresh_card = true
		elseif tok == "--no-forward" then
			args.no_forward = true
		elseif tok == "--refresh" then
			args.refresh = true
		elseif tok == "--sync" then
			args.sync = true
		elseif tok == "--with-fwd" then
			args.with_fwd = true
		elseif tok == "--json" then
			args.json = true
		elseif tok == "--set-uci" then
			args.set_uci = true
		elseif tok == "--status" then
			args.status = true
		elseif tok == "--dry-run" then
			args.dry_run = true
		elseif tok == "--retry-failed" then
			args.retry_failed = true
		elseif tok == "--card" and i < n then
			i = i + 1
			args.card = argv[i]
		elseif tok:sub(1, 7) == "--card=" then
			args.card = tok:sub(8)
		elseif tok == "--from" and i < n then
			i = i + 1
			args.from_dir = argv[i]
		elseif tok:sub(1, 7) == "--from=" then
			args.from_dir = tok:sub(8)
		elseif tok == "--to" and i < n then
			i = i + 1
			args.to_dir = argv[i]
		elseif tok:sub(1, 5) == "--to=" then
			args.to_dir = tok:sub(6)
		elseif tok == "--limit" and i < n then
			i = i + 1
			args.limit = tonumber(argv[i])
		elseif tok:sub(1, 8) == "--limit=" then
			args.limit = tonumber(tok:sub(9))
		else
			args.targets[#args.targets + 1] = tok
		end
		i = i + 1
	end
	return args
end

local DISPATCH = {
	sync = M.cmd_sync,
	cards = M.cmd_cards,
	recv = M.cmd_recv,
	status = M.cmd_status,
	count = M.cmd_count,
	delete = M.cmd_delete,
	migrate = M.cmd_migrate,
	forward = M.cmd_forward,
}

function M.main(argv)
	local args = M.parse_args(argv or {})
	if args.help or not args.cmd then
		io.write(USAGE)
		return args.help and 0 or 2
	end
	local fn = DISPATCH[args.cmd]
	if not fn then
		io.stderr:write("Unknown command: " .. tostring(args.cmd) .. "\n" .. USAGE)
		return 2
	end
	if args.cmd == "delete" and #args.targets == 0 then
		io.stderr:write("delete requires at least one target index or 'all'\n")
		return 2
	end
	config.configure_store_dir(args.store_dir or "")
	return fn(args)
end

return M
