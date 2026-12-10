-- Constants, UCI configuration, path/mount validation, locking, syslog, and safe subprocess execution.

local nixio = require("nixio")
local fs = require("nixio.fs")
local json = require("sms_store.json")

local M = {}

M.DEFAULT_STORE_DIR = "/etc/sms_store"
M.UCI_CONF_DIR = "/etc/config"
M.FORWARD_STATE_NAME = "forward_state.json"
M.DEFAULT_FORWARD_TEMPLATE = "[{card}] Forwarded from {sender}: {content}"
M.LOCK_FILE = "/tmp/sms_store.lock"
M.DEFAULT_PORT = "/dev/ttyUSB2"
M.DEFAULT_MAX_CAPACITY = 10000
M.CARD_META_REFRESH_INTERVAL = 300
M.SMS_TOOL_BIN = "/usr/bin/sms_tool"
M.CAPS_CACHE_TTL = 86400

M.FORBIDDEN_STORE_DIRS = {
	["/"] = true, ["/bin"] = true, ["/sbin"] = true, ["/usr"] = true,
	["/lib"] = true, ["/dev"] = true, ["/proc"] = true, ["/sys"] = true,
	["/rom"] = true, ["/overlay"] = true, ["/etc"] = true, ["/tmp"] = true,
	["/var"] = true, ["/mnt"] = true, ["/media"] = true,
}

M.FORBIDDEN_STORE_PREFIXES = {
	"/bin", "/sbin", "/usr", "/lib", "/dev", "/proc", "/sys", "/rom", "/overlay",
}

M.PLMN_CARRIERS = {
	["46000"] = "China Mobile",
	["46002"] = "China Mobile",
	["46004"] = "China Mobile",
	["46007"] = "China Mobile",
	["46008"] = "China Mobile",
	["46001"] = "China Unicom",
	["46006"] = "China Unicom",
	["46009"] = "China Unicom",
	["46003"] = "China Telecom",
	["46005"] = "China Telecom",
	["46011"] = "China Telecom",
	["46015"] = "China Broadnet",
}

M.FORWARD_STATES = { "pending", "inflight", "sent", "retry", "failed", "skipped", "dryrun" }
M.FORWARD_FINAL_PRIORITY = {
	sent = 5,
	failed = 4,
	skipped = 3,
	retry = 2,
	inflight = 1,
	dryrun = 1,
	pending = 0,
}

-- Active store paths; refreshed by configure_store_dir().
M.STORE_DIR = M.DEFAULT_STORE_DIR
M.CARDS_DIR = M.STORE_DIR .. "/cards"
M.INDEX_FILE = M.STORE_DIR .. "/cards.json"
M.LEGACY_V1_FILE = M.STORE_DIR .. "/messages.json"
M.ALIASES_FILE = M.STORE_DIR .. "/card_aliases.user"
M.FORWARD_STATE_FILE = M.STORE_DIR .. "/" .. M.FORWARD_STATE_NAME

local syslog_opened = false

function M.now_ts()
	return os.time()
end

function M.now_str()
	return os.date("%Y-%m-%d %H:%M:%S")
end

function M.sleep(seconds)
	seconds = tonumber(seconds) or 0
	if seconds <= 0 then
		return
	end
	local sec = math.floor(seconds)
	local nsec = math.floor((seconds - sec) * 1000000000)
	pcall(nixio.nanosleep, sec, nsec)
end

function M.log_syslog(msg)
	pcall(function()
		if not syslog_opened and type(nixio.openlog) == "function" then
			nixio.openlog("sms_local_store", "pid")
			syslog_opened = true
		end
		if type(nixio.syslog) == "function" then
			nixio.syslog("info", tostring(msg or ""))
		end
	end)
end

-- Execute argv array directly via fork/pipe/execp without invoking /bin/sh,
-- enforcing a hard wall-clock timeout and capturing stdout & stderr separately.
function M.exec_argv(argv, timeout)
	timeout = tonumber(timeout) or 15
	if type(argv) ~= "table" or #argv == 0 then
		return { stdout = "", stderr = "empty argv", returncode = 127 }
	end
	local r_out, w_out = nixio.pipe()
	local r_err, w_err = nixio.pipe()
	if not r_out or not r_err then
		if r_out then r_out:close(); w_out:close() end
		if r_err then r_err:close(); w_err:close() end
		return { stdout = "", stderr = "pipe failed", returncode = 1 }
	end

	local pid = nixio.fork()
	if not pid or pid < 0 then
		r_out:close(); w_out:close(); r_err:close(); w_err:close()
		return { stdout = "", stderr = "fork failed", returncode = 1 }
	end

	if pid == 0 then
		r_out:close()
		r_err:close()
		nixio.dup(w_out, nixio.stdout)
		nixio.dup(w_err, nixio.stderr)
		w_out:close()
		w_err:close()
		local devnull = nixio.open("/dev/null", "r")
		if devnull then
			nixio.dup(devnull, nixio.stdin)
			devnull:close()
		end
		nixio.execp(unpack(argv))
		os.exit(127)
	end

	w_out:close()
	w_err:close()
	r_out:setblocking(false)
	r_err:setblocking(false)

	local out_chunks, err_chunks = {}, {}
	local open_out, open_err = true, true
	local deadline = os.time() + math.max(1, math.ceil(timeout))
	local timed_out = false
	local poll_in = nixio.poll_flags("in")

	while open_out or open_err do
		local remain = deadline - os.time()
		if remain <= 0 then
			timed_out = true
			pcall(nixio.kill, pid, 9)
			break
		end
		local fds = {}
		if open_out then
			fds[#fds + 1] = { fd = r_out, events = poll_in }
		end
		if open_err then
			fds[#fds + 1] = { fd = r_err, events = poll_in }
		end
		local wait_ms = math.min(250, remain * 1000)
		local ready = nixio.poll(fds, wait_ms)
		if ready and ready > 0 then
			for _, item in ipairs(fds) do
				if item.revents and item.revents ~= 0 then
					local chunk, errno = item.fd:read(4096)
					if chunk == "" then
						if item.fd == r_out then open_out = false else open_err = false end
					elseif chunk and #chunk > 0 then
						if item.fd == r_out then
							out_chunks[#out_chunks + 1] = chunk
						else
							err_chunks[#err_chunks + 1] = chunk
						end
					elseif chunk == nil and errno ~= 11 and errno ~= 4 then
						if item.fd == r_out then open_out = false else open_err = false end
					end
				end
			end
		end
	end

	r_out:close()
	r_err:close()

	local rc = 1
	local _wpid, reason, code = nixio.waitpid(pid)
	if timed_out then
		rc = 124
		err_chunks[#err_chunks + 1] = "command timed out"
	elseif reason == "exited" and type(code) == "number" then
		rc = code
	elseif type(code) == "number" then
		rc = 128 + code
	end

	return {
		stdout = table.concat(out_chunks),
		stderr = table.concat(err_chunks),
		returncode = rc,
	}
end

-- Parse committed UCI config text directly so background CLI/cron reads
-- never get shadowed by uncommitted deltas in /tmp/.uci/<cfg>.
function M.parse_uci_text(raw)
	local types, values, lists = {}, {}, {}
	if type(raw) ~= "string" or raw == "" then
		return types, values
	end
	local pos, len = 1, #raw
	local current_sec = nil
	local anon_idx = 0

	local function skip_to_eol()
		local nl = raw:find("\n", pos, true)
		if nl then
			pos = nl + 1
		else
			pos = len + 1
		end
	end

	local function read_token()
		while pos <= len do
			local ch = raw:sub(pos, pos)
			if ch == " " or ch == "\t" then
				pos = pos + 1
			else
				break
			end
		end
		if pos > len then
			return nil
		end
		local ch0 = raw:sub(pos, pos)
		if ch0 == "\n" or ch0 == "\r" then
			return nil
		end
		if ch0 == "#" then
			skip_to_eol()
			return nil
		end
		local buf = {}
		local has_token = false
		while pos <= len do
			local ch = raw:sub(pos, pos)
			if ch == "'" then
				has_token = true
				pos = pos + 1
				local close = raw:find("'", pos, true)
				if close then
					buf[#buf + 1] = raw:sub(pos, close - 1)
					pos = close + 1
				else
					buf[#buf + 1] = raw:sub(pos)
					pos = len + 1
				end
			elseif ch == '"' then
				has_token = true
				pos = pos + 1
				while pos <= len do
					local c = raw:sub(pos, pos)
					if c == "\\" and pos < len then
						buf[#buf + 1] = raw:sub(pos + 1, pos + 1)
						pos = pos + 2
					elseif c == '"' then
						pos = pos + 1
						break
					else
						buf[#buf + 1] = c
						pos = pos + 1
					end
				end
			elseif ch == " " or ch == "\t" or ch == "\r" or ch == "\n" or ch == "#" then
				break
			elseif ch == "\\" and pos < len then
				has_token = true
				buf[#buf + 1] = raw:sub(pos + 1, pos + 1)
				pos = pos + 2
			else
				has_token = true
				buf[#buf + 1] = ch
				pos = pos + 1
			end
		end
		if not has_token then
			return nil
		end
		return table.concat(buf)
	end

	while pos <= len do
		local tokens = {}
		while pos <= len do
			local tok = read_token()
			if not tok then
				break
			end
			tokens[#tokens + 1] = tok
		end
		-- Consume end-of-line (or trailing comment already consumed)
		while pos <= len do
			local ch = raw:sub(pos, pos)
			if ch == "\r" then
				pos = pos + 1
			elseif ch == "\n" then
				pos = pos + 1
				break
			else
				break
			end
		end

		local cmd = tokens[1]
		if cmd == "package" then
			current_sec = nil
		elseif cmd == "config" then
			local stype = tokens[2]
			if stype and stype ~= "" then
				local sname = tokens[3]
				if not sname or sname == "" then
					anon_idx = anon_idx + 1
					sname = string.format("cfg%06x", anon_idx)
				end
				current_sec = sname
				types[sname] = stype
				values[sname] = values[sname] or {}
				lists[sname] = lists[sname] or {}
			end
		elseif cmd == "option" and current_sec then
			local k = tokens[2]
			if k and k ~= "" then
				values[current_sec][k] = tokens[3] or ""
				lists[current_sec][k] = nil
			end
		elseif cmd == "list" and current_sec then
			local k = tokens[2]
			if k and k ~= "" then
				local v = tokens[3] or ""
				local lst = lists[current_sec][k]
				if not lst then
					lst = { v }
					lists[current_sec][k] = lst
				else
					lst[#lst + 1] = v
				end
				values[current_sec][k] = table.concat(lst, " ")
			end
		end
	end

	return types, values
end

function M.uci_dump(cfg)
	cfg = tostring(cfg or "sms_tool")
	if not cfg:match("^[A-Za-z0-9_%-]+$") then
		return {}, {}
	end
	local path = (M.UCI_CONF_DIR or "/etc/config") .. "/" .. cfg
	local raw = fs.readfile(path)
	if not raw then
		return {}, {}
	end
	return M.parse_uci_text(raw)
end

function M.uci_get(key, default)
	default = default or ""
	local cfg, sec, opt = tostring(key or ""):match("^([^.]+)%.([^.]+)%.([^.]+)$")
	if not cfg then
		return default
	end
	local _types, values = M.uci_dump(cfg)
	local sec_tbl = type(values) == "table" and values[sec] or nil
	local val = type(sec_tbl) == "table" and sec_tbl[opt] or nil
	if val ~= nil and tostring(val) ~= "" then
		return tostring(val)
	end
	return default
end

function M.get_read_port()
	return M.uci_get("sms_tool.general.readport", M.DEFAULT_PORT)
end

function M.get_card_key_mode()
	local mode = M.uci_get("sms_tool.general.card_key_mode", "iccid"):lower()
	if mode ~= "iccid" and mode ~= "apn" and mode ~= "cnum" then
		return "iccid"
	end
	return mode
end

function M.sanitize_card_id(raw)
	if not raw or raw == "" then
		return ""
	end
	local s = tostring(raw):gsub("^%s+", ""):gsub("%s+$", "")
	return s:gsub("[^A-Za-z0-9_%-]", "")
end

function M.get_default_card_view()
	local view = M.sanitize_card_id(M.uci_get("sms_tool.general.default_card_view", "current"))
	return view ~= "" and view or "current"
end

function M.as_int(value, default, minimum, maximum)
	minimum = minimum or 0
	maximum = maximum or 100000
	if value == nil then
		return default
	end
	local s = tostring(value):gsub("^%s+", ""):gsub("%s+$", "")
	if not s:match("^%-?%d+$") then
		return default
	end
	local num = tonumber(s)
	if not num then
		return default
	end
	if num < minimum then num = minimum end
	if num > maximum then num = maximum end
	return math.floor(num)
end

function M.as_epoch(value, default)
	default = default or 0
	if value == nil then
		return default
	end
	local s = tostring(value):gsub("^%s+", ""):gsub("%s+$", "")
	if not s:match("^%-?%d+$") then
		return default
	end
	local num = tonumber(s)
	return num and math.floor(num) or default
end

function M.as_flag(value, default)
	if value == nil or value == "" then
		return default == true
	end
	if type(value) == "boolean" then
		return value
	end
	local v = tostring(value):gsub("^%s+", ""):gsub("%s+$", ""):lower()
	return v == "1" or v == "true" or v == "on" or v == "yes" or v == "enabled"
end

function M.split_terms(raw)
	local out = {}
	for part in tostring(raw or ""):gmatch("[^,;%s]+") do
		local p = part:gsub("^%s+", ""):gsub("%s+$", ""):lower()
		if p ~= "" then
			out[#out + 1] = p
		end
	end
	return out
end

function M.validate_store_dir(path)
	if type(path) ~= "string" then
		return nil, "Path must be a string"
	end
	local raw = path:gsub("^%s+", ""):gsub("%s+$", "")
	if raw == "" then
		return nil, "Path cannot be empty"
	end
	if raw:find("[%z\1-\31\127]") then
		return nil, "Path contains control characters"
	end
	if raw:sub(1, 1) ~= "/" then
		return nil, "Must be an absolute path (starting with /)"
	end
	if raw:gsub("/", "") == "" then
		return nil, "Root directory '/' is not allowed"
	end
	if not raw:match("^/[A-Za-z0-9%._%-/]+$") then
		return nil, "Path may only contain letters, digits, '.', '_', '-', and '/'"
	end
	if raw:find("//", 1, true) then
		return nil, "Path cannot contain consecutive slashes ('//')"
	end
	local segments = {}
	for seg in raw:gmatch("[^/]+") do
		if seg == "." or seg == ".." then
			return nil, "Path cannot contain '.' or '..' segments"
		end
		segments[#segments + 1] = seg
	end
	local norm = "/" .. table.concat(segments, "/")
	if M.FORBIDDEN_STORE_DIRS[norm] then
		return nil, "System directory '" .. norm .. "' is not allowed"
	end
	for _, prefix in ipairs(M.FORBIDDEN_STORE_PREFIXES) do
		if norm == prefix or norm:sub(1, #prefix + 1) == prefix .. "/" then
			return nil, "Archive cannot be placed under system directory '" .. prefix .. "'"
		end
	end
	if #norm > 180 then
		return nil, "Path is too long (max 180 characters)"
	end
	local ftype = fs.stat(norm, "type")
	if ftype ~= nil and ftype ~= "dir" then
		return nil, "'" .. norm .. "' already exists and is not a directory"
	end
	return norm, ""
end

function M.store_dir_from_uci()
	local val = M.uci_get("sms_tool.general.store_dir", "")
	local norm, err = M.validate_store_dir(val)
	if norm then
		return norm
	end
	if val ~= "" then
		M.log_syslog("Ignoring invalid store_dir '" .. val .. "': " .. tostring(err))
	end
	return M.DEFAULT_STORE_DIR
end

function M.configure_store_dir(override)
	local candidate = (override and override ~= "") and override or M.store_dir_from_uci()
	local norm, err = M.validate_store_dir(candidate)
	if not norm then
		if candidate ~= M.DEFAULT_STORE_DIR then
			M.log_syslog("Invalid store dir '" .. tostring(candidate) .. "' (" .. tostring(err)
				.. "), falling back to " .. M.DEFAULT_STORE_DIR)
		end
		norm = M.DEFAULT_STORE_DIR
	end
	M.STORE_DIR = norm
	M.CARDS_DIR = norm .. "/cards"
	M.INDEX_FILE = norm .. "/cards.json"
	M.LEGACY_V1_FILE = norm .. "/messages.json"
	M.ALIASES_FILE = norm .. "/card_aliases.user"
	M.FORWARD_STATE_FILE = norm .. "/" .. M.FORWARD_STATE_NAME
	return M.STORE_DIR
end

-- Resolve symlinks even when the target leaf directory does not yet exist
-- (equivalent to Python os.path.realpath).
function M.resolve_realpath(path)
	if type(path) ~= "string" or path == "" then
		return path
	end
	local direct = fs.realpath(path)
	if direct then
		return direct
	end
	local tail = {}
	local cur = path:gsub("/+$", "")
	while cur ~= "" and cur ~= "/" do
		local parent, leaf = cur:match("^(.*)/([^/]+)$")
		if not leaf then
			break
		end
		table.insert(tail, 1, leaf)
		cur = parent == "" and "/" or parent
		local rp = fs.realpath(cur)
		if rp then
			if rp == "/" then
				return "/" .. table.concat(tail, "/")
			end
			return rp .. "/" .. table.concat(tail, "/")
		end
	end
	return path
end

function M.is_parent_or_child(path_a, path_b)
	local a = tostring(path_a or ""):gsub("/+$", "")
	local b = tostring(path_b or ""):gsub("/+$", "")
	if a == "" or b == "" then
		return false
	end
	if a == b then
		return true
	end
	if a:sub(1, #b + 1) == b .. "/" then
		return true
	end
	if b:sub(1, #a + 1) == a .. "/" then
		return true
	end
	return false
end

function M.is_mountpoint(dir)
	local st = fs.stat(dir)
	if not st or st.type ~= "dir" then
		return false
	end
	local parent = dir:match("^(.*)/[^/]+$")
	if not parent or parent == "" then
		parent = "/"
	end
	local pst = fs.stat(parent)
	if pst and st.dev ~= nil and pst.dev ~= nil and st.dev ~= pst.dev then
		return true
	end
	-- Fallback check in /proc/mounts (covers bind mounts on the same device)
	local f = io.open("/proc/mounts", "r")
	if f then
		for line in f:lines() do
			local mnt = line:match("^%S+%s+(%S+)")
			if mnt == dir then
				f:close()
				return true
			end
		end
		f:close()
	end
	return false
end

function M.is_storage_path_ready(store_dir)
	local path = (store_dir and store_dir ~= "") and store_dir or M.STORE_DIR
	local parts = {}
	for seg in path:gmatch("[^/]+") do
		parts[#parts + 1] = seg
	end
	if #parts >= 2 and (parts[1] == "mnt" or parts[1] == "media") then
		local cur = "/" .. parts[1]
		for i = 2, #parts do
			cur = cur .. "/" .. parts[i]
			if M.is_mountpoint(cur) then
				return true
			end
		end
		return false
	end
	return true
end

function M.acquire_lock(nonblock, wait_seconds)
	wait_seconds = tonumber(wait_seconds) or 0
	local flags = nixio.open_flags("rdwr", "creat")
	local fd = nixio.open(M.LOCK_FILE, flags, "600")
	if not fd then
		return nil
	end
	if not nonblock then
		local ok = fd:lock("lock")
		if ok then
			return fd
		end
		fd:close()
		return nil
	end
	local steps = math.max(0, math.ceil(wait_seconds / 0.1))
	for i = 0, steps do
		local ok = fd:lock("tlock")
		if ok then
			return fd
		end
		if i < steps then
			M.sleep(0.1)
		end
	end
	fd:close()
	return nil
end

function M.release_lock(fd)
	if not fd then
		return
	end
	pcall(function()
		fd:lock("ulock")
	end)
	pcall(function()
		fd:close()
	end)
end

function M.format_safe_json(obj)
	return json.encode_safe(obj)
end

return M
