-- Copyright 2020-2023 Rafa� Wabik (IceG) - From eko.one.pl forum
-- Licensed to the GNU General Public License v3.0.

local util = require "luci.util"
local fs = require "nixio.fs"
local sys = require "luci.sys"
local http = require "luci.http"
local dispatcher = require "luci.dispatcher"
local http = require "luci.http"
local sys = require "luci.sys"
local uci = require "luci.model.uci".cursor()

local USSD_FILE_PATH = "/etc/config/ussd.user"
local PHB_FILE_PATH = "/etc/config/phonebook.user"
local SMSC_FILE_PATH = "/etc/config/smscommands.user"
local AT_FILE_PATH = "/etc/config/atcmds.user"

local DEFAULT_STORE_DIR = "/etc/sms_store"
local DEFAULT_FORWARD_TEMPLATE = "[{card}] Forwarded from {sender}: {content}"
local KEEP_FILE_PATH = "/lib/upgrade/keep.d/luci-app-sms-tool"
local MIGRATE_SCRIPT = "/usr/bin/sms_local_store"
local FORBIDDEN_STORE_DIRS = {
	"/bin", "/sbin", "/usr", "/lib", "/dev", "/proc", "/sys",
	"/rom", "/overlay", "/etc", "/tmp", "/var", "/mnt", "/media"
}
-- Subtrees that must never receive the archive (read-only / pseudo filesystems).
local FORBIDDEN_STORE_PREFIXES = {
	"/bin", "/sbin", "/usr", "/lib", "/dev", "/proc", "/sys", "/rom", "/overlay"
}

-- Validate/normalize a user supplied persistent store directory.
-- Returns (normalized_path, nil) on success or (nil, error_message).
local function sanitize_store_dir(path)
	if type(path) ~= "string" then
		return nil, "Path must be a string"
	end
	local raw = path:gsub("^%s+", ""):gsub("%s+$", "")
	if raw == "" then
		return nil, "Path cannot be empty"
	end
	if raw:sub(1, 1) ~= "/" then
		return nil, "Must be an absolute path (starting with /)"
	end
	if raw:gsub("/", "") == "" then
		return nil, "Root directory '/' is not allowed"
	end
	if raw:find("[%z\1-\31\127]") then
		return nil, "Path contains control characters"
	end
	if not raw:match("^/[%w%._%-/]+$") then
		return nil, "Path may only contain letters, digits, '.', '_', '-', and '/'"
	end
	if raw:find("//", 1, true) then
		return nil, "Path cannot contain consecutive slashes ('//')"
	end
	for seg in raw:gmatch("[^/]+") do
		if seg == "." or seg == ".." then
			return nil, "Path cannot contain '.' or '..' segments"
		end
	end
	local norm = raw:gsub("/+$", "")
	if norm == "" then
		return nil, "Root directory '/' is not allowed"
	end
	for _, bad in ipairs(FORBIDDEN_STORE_DIRS) do
		if norm == bad then
			return nil, "System directory '" .. bad .. "' is not allowed"
		end
	end
	for _, prefix in ipairs(FORBIDDEN_STORE_PREFIXES) do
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
	return norm, nil
end

local function html_escape(s)
	return tostring(s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;")
end

local function resolve_store_dir()
	local norm = sanitize_store_dir(tostring(uci:get("sms_tool", "general", "store_dir") or ""))
	return norm or DEFAULT_STORE_DIR
end

-- Store directory currently in use; updated after a successful migration so
-- other options committed in the same pass write to the new location.
local active_store_dir = resolve_store_dir()
local initial_aliases_raw = (fs.readfile(active_store_dir .. "/card_aliases.user") or ""):gsub("\r\n", "\n")
local migrated_this_pass = false

local led = uci:get("sms_tool", "general", "smsled") or ""
local dsled = tostring(uci:get("sms_tool", "general", "ledtype") or "")
local ledtime = tostring(uci:get("sms_tool", "general", "checktime") or "")
local initial_lednotify = tostring(uci:get("sms_tool", "general", "lednotify") or "0")
local lednotify_handled = false

local m
local s
local dev1, dev2, dev3, dev4, leds
local try_devices1 = nixio.fs.glob("/dev/tty[A-Z][A-Z]*")
local try_devices2 = nixio.fs.glob("/dev/tty[A-Z][A-Z]*")
local try_devices3 = nixio.fs.glob("/dev/tty[A-Z][A-Z]*")
local try_devices4 = nixio.fs.glob("/dev/tty[A-Z][A-Z]*")
local try_leds = nixio.fs.glob("/sys/class/leds/*")


local devv = uci:get("sms_tool", "general", "readport") or ""

local smsmem = tostring(uci:get("sms_tool", "general", "storage") or "LOCAL")

local statusb
if smsmem == "LOCAL" then
	statusb = luci.util.exec("/usr/bin/sms_local_store status 2>/dev/null")
elseif devv ~= "" then
	statusb = luci.util.exec("sms_tool -s".. smsmem .. " -d ".. devv .. " status 2>/dev/null")
else
	statusb = ""
end

local smscount = statusb:match("used:%s*(%d+)") or "0"

m = Map("sms_tool", translate("Configuration sms-tool"),
	translate("Configuration panel for sms_tool and gui application."))

s = m:section(NamedSection, 'general' , "sms_tool" , "" .. translate(""))
s.anonymous = true
s:tab("sms", translate("SMS Settings"))
s:tab("ussd", translate("USSD Codes Settings"))
s:tab("at", translate("AT Commands Settings"))
s:tab("info", translate("Notification Settings"))
s:tab("forward", translate("Forwarding Rules"))

this_tab = "sms"

dev1 = s:taboption(this_tab, Value, "readport", translate("SMS Reading Port"))
if try_devices1 then
local node
for node in try_devices1 do
dev1:value(node, node)
end
end

mem = s:taboption(this_tab, ListValue, "storage", translate("Message storage area"), translate("Messages are stored in a specific location (for example, on the SIM card or modem memory), but other areas may also be available depending on the type of device."))
mem.default = "LOCAL"
mem:value("LOCAL", translate("Router local storage") .. " (" .. active_store_dir .. ")")
mem:value("ME", translate("Modem memory"))
mem:value("SM", translate("SIM card"))
mem.rmempty = true

sdir = s:taboption(this_tab, Value, "store_dir", translate("Local Archive Directory"), translate("Directory for local SMS persistence on the router. Default is '/etc/sms_store'; you can move it to external storage (e.g. '/mnt/mmcblk1p1/sms_store'). Clicking 'Save & Apply' safely migrates existing per-SIM archives and aliases across filesystems, keeping the old data and configuration intact on failure."))
sdir.default = DEFAULT_STORE_DIR
sdir.rmempty = true
sdir:depends("storage", "LOCAL")

function sdir.cfgvalue(self, section)
	return resolve_store_dir()
end

function sdir.validate(self, value)
	local norm, err = sanitize_store_dir(value)
	if not norm then
		return nil, err
	end
	return norm
end

-- Update /lib/upgrade/keep.d so sysupgrade keeps the archive only when it
-- lives on the overlay (persistent) and not on an external mount.
local function update_keep_file(store_dir)
	local keep = (store_dir:sub(1, 5) == "/etc/" or store_dir:sub(1, 6) == "/root/")
	if keep then
		fs.mkdirr("/lib/upgrade/keep.d")
		fs.writefile(KEEP_FILE_PATH, store_dir .. "/\n")
	else
		pcall(function()
			if fs.access(KEEP_FILE_PATH) then
				fs.unlink(KEEP_FILE_PATH)
			end
		end)
	end
end

local function run_store_migrate(old_dir, new_dir)
	local cmd = MIGRATE_SCRIPT .. " migrate --from '" .. old_dir .. "' --to '" .. new_dir .. "' --set-uci 2>&1"
	local p = io.popen(cmd)
	if not p then
		return nil, "Failed to execute migration script " .. MIGRATE_SCRIPT
	end
	local out = p:read("*a") or ""
	local ok = p:close()
	out = out:gsub("^%s+", ""):gsub("%s+$", "")
	local parsed = nil
	local jok, jsonc = pcall(require, "luci.jsonc")
	if jok and jsonc and type(jsonc.parse) == "function" then
		local pok, obj = pcall(jsonc.parse, out)
		if pok and type(obj) == "table" then
			parsed = obj
		end
	end
	if ok and ((parsed and parsed.ok == true) or (not parsed and out:find('"ok":true', 1, true))) then
		local msg = (parsed and parsed.message) or out:match('"message":"([^"]*)"')
		if not msg or msg == "" then
			msg = "Migrated local SMS archive to " .. new_dir
		end
		return tostring(msg), nil
	end
	local msg = (parsed and parsed.error) or out:match('"error":"([^"]*)"')
	if not msg or msg == "" then
		msg = out
		if #msg > 400 then
			msg = msg:sub(1, 400) .. "..."
		end
		if msg == "" then
			msg = "Migration script produced no output (non-zero exit status)"
		end
	end
	return nil, tostring(msg)
end

function sdir.write(self, section, value)
	local new_dir, nerr = sanitize_store_dir(value)
	if not new_dir then
		self:add_error(section, "invalid", nerr)
		return nil
	end
	local old_dir = resolve_store_dir()
	if new_dir == old_dir then
		active_store_dir = new_dir
		update_keep_file(new_dir)
		return Value.write(self, section, new_dir)
	end

	local notice, merr = run_store_migrate(old_dir, new_dir)
	if not notice then
		local text = translate("Local archive migration failed:") .. " " .. tostring(merr)
		self:add_error(section, "invalid", text)
		m.errmessage = text
		if m.description then
			m.description = m.description .. "<br/><span style=\"color:#c00\">" .. html_escape(text) .. "</span>"
		end
		return nil
	end

	active_store_dir = new_dir
	migrated_this_pass = true
	update_keep_file(new_dir)
	-- Refresh option descriptions for the immediate post-save render
	if ckm then
		ckm.description = translate("Primary key used to split per-SIM local archive files") .. " (" .. active_store_dir .. "/cards/*.json)."
	end
	if calias then
		calias.description = translate("One entry per line: 'ICCID(or card_id);Phone or label', saved to") .. " '" .. active_store_dir .. "/card_aliases.user'. " .. translate("Useful for labeling SIM cards without a stored MSISDN.")
	end
	if m.description then
		m.description = m.description .. "<br/><span style=\"color:#2a7\">" .. html_escape(notice) .. "</span>"
	end
	return Value.write(self, section, new_dir)
end

ckm = s:taboption(this_tab, ListValue, "card_key_mode", translate("Per-SIM Storage Key"), translate("Primary key used to split per-SIM local archive files") .. " (" .. active_store_dir .. "/cards/*.json).")
ckm.default = "iccid"
ckm:value("iccid", translate("By SIM ICCID (recommended, unique)"))
ckm:value("cnum", translate("Prefer phone number (fallback to ICCID)"))
ckm:value("apn", translate("By active APN (fallback to ICCID)"))
ckm:depends("storage", "LOCAL")
ckm.rmempty = true

dcv = s:taboption(this_tab, ListValue, "default_card_view", translate("Default Inbox View"), translate("Default filter when opening Received Messages: active SIM only or all SIMs combined."))
dcv.default = "current"
dcv:value("current", translate("Currently inserted SIM"))
dcv:value("all", translate("All SIMs combined"))
dcv:depends("storage", "LOCAL")
dcv.rmempty = true

calias = s:taboption(this_tab, TextValue, "card_aliases", translate("SIM Card Aliases"), translate("One entry per line: 'ICCID(or card_id);Phone or label', saved to") .. " '" .. active_store_dir .. "/card_aliases.user'. " .. translate("Useful for labeling SIM cards without a stored MSISDN."))
calias.rows = 5
calias.rmempty = true
calias:depends("storage", "LOCAL")

function calias.cfgvalue(self, section)
	return fs.readfile(active_store_dir .. "/card_aliases.user") or ""
end

function calias.write(self, section, value)
	local norm_val = (value or ""):gsub("\r\n", "\n")
	if migrated_this_pass and norm_val:gsub("%s+$", "") == initial_aliases_raw:gsub("%s+$", "") then
		-- User migrated store_dir without editing aliases; keep merged target aliases intact.
		return true
	end
	fs.mkdirr(active_store_dir)
	if norm_val:match("^%s*$") then
		pcall(function()
			if fs.access(active_store_dir .. "/card_aliases.user") then
				fs.unlink(active_store_dir .. "/card_aliases.user")
			end
		end)
	else
		fs.writefile(active_store_dir .. "/card_aliases.user", norm_val)
	end
	return true
end

function calias.remove(self, section)
	if migrated_this_pass and initial_aliases_raw:match("^%s*$") then
		-- Preserve existing target aliases when source had no aliases before migration.
		return true
	end
	pcall(function()
		if fs.access(active_store_dir .. "/card_aliases.user") then
			fs.unlink(active_store_dir .. "/card_aliases.user")
		end
	end)
	return true
end

local msm = s:taboption(this_tab, Flag, "mergesms", translate("Merge split messages"), translate("Checking this option will make it easier to read the messages, but it will cause a discrepancy in the number of messages shown and received."))
msm.rmempty = false

msma = s:taboption(this_tab, ListValue, "algorithm", translate("Merge algorithm"), translate(""))
msma.default = "Simple"
msma:value("Simple", translate("Simple (merge without sorting)"))
msma:value("Advanced", translate("Advanced (merges with sorting)"))
msma:depends("mergesms", "1")
msma.rmempty = true

msmd = s:taboption(this_tab, ListValue, "direction", translate("Direction of message merging"), translate(""))
msmd.default = "Start"
msmd:value("Start", translate("From beginning to end"))
msmd:value("End", translate("From end to beginning"))
msmd:depends("algorithm", "Advanced")
msmd.rmempty = true

dev2 = s:taboption(this_tab, Value, "sendport", translate("SMS Sending Port"))
if try_devices2 then
local node
for node in try_devices2 do
dev2:value(node, node)
end
end

local t = s:taboption(this_tab, Value, "pnumber", translate("Prefix Number"), translate("The phone number should be preceded by the country prefix (for Poland it is 48, without '+'). If the number is 5, 4 or 3 characters, it is treated as 'short' and should not be preceded by a country prefix."))
t.rmempty = true
t.default = 48

local f = s:taboption(this_tab, Flag, "prefix", translate("Add Prefix to Phone Number"), translate("Automatically add prefix to the phone number field."))
f.rmempty = false


local i = s:taboption(this_tab, Flag, "information", translate("Explanation of number and prefix"), translate("In the tab for sending SMSes, show an explanation of the prefix and the correct phone number."))
i.rmempty = false

local ta = s:taboption(this_tab, TextValue, "user_phonebook", translate("User Phonebook"), translate("Each line must have the following format: 'Contact name;Phone number'. Save to file '/etc/config/phonebook.user'."))
ta.rows = 7
ta.rmempty = false

function ta.cfgvalue(self, section)
    return fs.readfile(PHB_FILE_PATH)
end

function ta.write(self, section, value)
    		value = value:gsub("\r\n", "\n")
    		fs.writefile(PHB_FILE_PATH, value)
end

this_taba = "ussd"

dev3 = s:taboption(this_taba, Value, "ussdport", translate("USSD Sending Port"))
if try_devices3 then
local node
for node in try_devices3 do
dev3:value(node, node)
end
end

local u = s:taboption(this_taba, Flag, "ussd", translate("Sending USSD Code in plain text"), translate("Send the USSD code in plain text. Command is not being coded to the PDU."))
u.rmempty = false

local p = s:taboption(this_taba, Flag, "pdu", translate("Receive message without PDU decoding"), translate("Receive and display the message without decoding it as a PDU."))
p.rmempty = false

local tb = s:taboption(this_taba, TextValue, "user_ussd", translate("User USSD Codes"), translate("Each line must have the following format: 'Code name;Code'. Save to file '/etc/config/ussd.user'."))
tb.rows = 7
tb.rmempty = true

function tb.cfgvalue(self, section)
    return fs.readfile(USSD_FILE_PATH)
end

function tb.write(self, section, value)
    		value = value:gsub("\r\n", "\n")
    		fs.writefile(USSD_FILE_PATH, value)
end

this_tabc = "at"

dev4 = s:taboption(this_tabc, Value, "atport", translate("AT Commands Sending Port"))
if try_devices4 then
local node
for node in try_devices4 do
dev4:value(node, node)
end
end

local tat = s:taboption(this_tabc, TextValue, "user_at", translate("User AT Commands"), translate("Each line must have the following format: 'AT Command name;AT Command'. Save to file '/etc/config/atcmds.user'."))
tat.rows = 20
tat.rmempty = true

function tat.cfgvalue(self, section)
    return fs.readfile(AT_FILE_PATH)
end

function tat.write(self, section, value)
    		value = value:gsub("\r\n", "\n")
    		fs.writefile(AT_FILE_PATH, value)
end

this_tabb = "info"

local uw = s:taboption(this_tabb, Flag, "lednotify", translate("Notify new messages"), translate("The LED informs about a new message. Before activating this function, please config and save the SMS reading port, time to check SMS inbox and select the notification LED."))
uw.rmempty = false

function uw.write(self, section, value)
	local res = Flag.write(self, section, value)
	if lednotify_handled or tostring(value or "0") == initial_lednotify then
		return res
	end
	lednotify_handled = true
	if devv ~= "" and smscount ~= nil then
		local cur_led = m.uci:get("sms_tool", "general", "smsled") or led
		local cur_dsled = tostring(m.uci:get("sms_tool", "general", "ledtype") or dsled)
		local cur_prestart = tostring(m.uci:get("sms_tool", "general", "prestart") or "6"):match("^%d+$") or "6"
		if value == "1" then
			fs.writefile("/etc/config/sms_count", tostring(smscount) .. "\n")
			luci.sys.call("/etc/init.d/smsled enable;/etc/init.d/smsled start")
			luci.sys.call("/sbin/cronsync.sh 1 " .. cur_prestart)
		elseif value == "0" then
			luci.sys.call("/etc/init.d/smsled stop;/etc/init.d/smsled disable")
			if cur_dsled == "D" and cur_led ~= "" and not cur_led:find("/", 1, true) and not cur_led:find("..", 1, true) then
				local bpath = "/sys/class/leds/" .. cur_led .. "/brightness"
				if fs.access(bpath) then
					fs.writefile(bpath, "0\n")
				end
			end
			luci.sys.call("/sbin/cronsync.sh 0")
		end
	end
	return res
end

local time = s:taboption(this_tabb, Value, "checktime", translate("Check inbox every minute(s)"), translate("Specify how many minutes you want your inbox to be checked."))
time.rmempty = false
time.maxlength = 2
time.default = 5

function time.validate(self, value)
	if ( tonumber(value) < 60 and tonumber(value) > 0 ) then
	return value
	end
end

sync = s:taboption(this_tabb, ListValue, "prestart", translate("Restart the inbox checking process every"), translate("The process will restart at the selected time interval. This will eliminate the delay in checking your inbox."))
sync.default = "6"
sync:value("4", translate("4h"))
sync:value("6", translate("6h"))
sync:value("8", translate("8h"))
sync:value("12", translate("12h"))
sync.rmempty = true


leds = s:taboption(this_tabb, Value, "smsled", translate("Notification LED"), translate("Select the notification LED."))
if try_leds then
local node
local status
for node in try_leds do
local status = node
local all = string.sub (status, 17)
leds:value(all, all)
end
end

oled = s:taboption(this_tabb, ListValue, "ledtype", translate("The diode is dedicated only to these notifications"), translate("Select 'No' in case the router has only one LED or if the LED is multi-tasking."))
oled.default = "D"
oled:value("S", translate("No"))
oled:value("D", translate("Yes"))
oled.rmempty = true

local timeon = s:taboption(this_tabb, Value, "ledtimeon", translate("Turn on the LED for seconds(s)"), translate("Specify for how long the LED should be on."))
timeon.rmempty = false
timeon.maxlength = 3
timeon.default = 1

local timeoff = s:taboption(this_tabb, Value, "ledtimeoff", translate("Turn off the LED for seconds(s)"), translate("Specify for how long the LED should be off."))
timeoff.rmempty = false
timeoff.maxlength = 3
timeoff.default = 5

-- --------------------------------------------------------------------------
-- SMS Forwarding (per-ICCID rules stored in 'config forward' sections)
-- --------------------------------------------------------------------------

local function read_store_json(relpath)
	local path = active_store_dir .. "/" .. relpath
	local raw = fs.readfile(path)
	if not raw then
		return nil
	end
	local ok, jsonc = pcall(require, "luci.jsonc")
	if not ok or not jsonc then
		return nil
	end
	local parsed_ok, obj = pcall(jsonc.parse, raw)
	if parsed_ok then
		return obj
	end
	return nil
end

local function read_card_aliases()
	local out = {}
	local raw = fs.readfile(active_store_dir .. "/card_aliases.user")
	if not raw then
		return out
	end
	for line in raw:gmatch("[^\n]+") do
		line = line:gsub("^%s+", ""):gsub("%s+$", "")
		if line ~= "" and line:sub(1, 1) ~= "#" then
			local key, value = line:match("^([^;=]+)[;=](.+)$")
			if key and value then
				out[key:gsub("%s+", ""):upper()] = value
			end
		end
	end
	return out
end

local function build_forward_rows()
	local rows = {}
	local by_iccid = {}
	local aliases = read_card_aliases()
	local index = read_store_json("cards.json")
	if index and type(index.cards) == "table" then
		for cid, meta in pairs(index.cards) do
			local iccid = tostring((meta or {}).iccid or "")
			if cid ~= "legacy" and iccid ~= "" then
				local safe = tostring(cid):gsub("[^%w_%-]", "")
				local alias = aliases[iccid:upper()] or aliases[tostring(cid):upper()]
				local carrier = tostring((meta or {}).carrier or "")
				local label
				if alias then
					label = alias
				else
					label = (carrier ~= "" and carrier or "SIM") .. " - " .. iccid:sub(-4)
				end
				local row = {
					iccid = iccid,
					label = label,
					section = "fwd_" .. safe,
					enabled = true,
				}
				by_iccid[iccid:upper()] = row
				rows[#rows + 1] = row
			end
		end
	end
	local existed = {}
	m.uci:foreach("sms_tool", "forward", function(sec)
		existed[#existed + 1] = sec
	end)
	for _, sec in ipairs(existed) do
		local iccid = tostring(sec.iccid or "")
		local name = tostring(sec[".name"] or "")
		if iccid ~= "" and iccid ~= "*" and name ~= "" then
			local sec_enabled = (tostring(sec.enabled or "1") ~= "0")
			local row = by_iccid[iccid:upper()]
			if row then
				row.section = name
				row.enabled = sec_enabled
			else
				local label = tostring(sec.note or "")
				if label == "" then
					label = iccid:sub(-4) ~= "" and ("ICCID - " .. iccid:sub(-4)) or name
				end
				local row2 = { iccid = iccid, label = label, section = name, enabled = sec_enabled }
				by_iccid[iccid:upper()] = row2
				rows[#rows + 1] = row2
			end
		end
	end
	table.sort(rows, function(a, b)
		return a.label < b.label
	end)
	return rows
end

local fw_enable = s:taboption("forward", Flag, "forward_enable", translate("Enable SMS Forwarding"),
	translate("Forward newly received SMS to the target number configured for the active SIM (matched by ICCID). Disabled by default; enabling only forwards new incoming messages, not existing history."))
fw_enable.rmempty = false

local fw_use_tpl = s:taboption("forward", Flag, "forward_use_template", translate("Use Forwarding Template"),
	translate("When enabled, wrap forwarded messages with the template below. Disable to forward the original message body directly (useful for diagnosing carrier content filtering)."))
fw_use_tpl.default = "1"
fw_use_tpl.rmempty = false

local fw_template = s:taboption("forward", Value, "forward_template", translate("Forwarding Template"),
	translate("Placeholders: {card} alias, {sender} sender, {content} body, {time} timestamp, {index} local index, {iccid} ICCID. Default:") .. " " .. DEFAULT_FORWARD_TEMPLATE)
fw_template.default = DEFAULT_FORWARD_TEMPLATE
fw_template:depends("forward_use_template", "1")
fw_template.rmempty = true
function fw_template.remove(self, section)
	if fw_use_tpl:formvalue(section) then
		return Value.remove(self, section)
	end
	-- Preserve saved custom template while template wrapping is toggled off.
	return false
end

local fw_sendport = s:taboption("forward", Value, "forward_sendport", translate("Forwarding Send Port"),
	translate("Leave empty to reuse the sending port configured in SMS Settings (sendport)."))
fw_sendport.rmempty = true
local try_devices_fw = nixio.fs.glob("/dev/tty[A-Z][A-Z]*")
if try_devices_fw then
	local node
	for node in try_devices_fw do
		fw_sendport:value(node, node)
	end
end

local fw_scope = s:taboption("forward", ListValue, "forward_scope", translate("Forwarding Scope"),
	translate("Active SIM only: forward only messages belonging to the currently inserted SIM (recommended to avoid sending Card A messages over Card B)."))
fw_scope.default = "current"
fw_scope:value("current", translate("Currently inserted SIM only"))
fw_scope:value("all", translate("Pending messages from all SIMs"))
fw_scope.rmempty = true

local fw_long = s:taboption("forward", ListValue, "forward_long_mode", translate("Long SMS Handling"),
	translate("truncate = merge and truncate to a single SMS (default); split = send as multipart SMS; skip = do not forward."))
fw_long.default = "truncate"
fw_long:value("truncate", translate("Truncate to single SMS"))
fw_long:value("split", translate("Split into multipart SMS (multi-part billing)"))
fw_long:value("skip", translate("Skip long messages"))
fw_long.rmempty = true

local fw_max_parts = s:taboption("forward", Value, "forward_max_parts", translate("Max Parts per Long SMS"),
	translate("Maximum SMS parts per logical message in split mode (excess is truncated to cap costs). Default: 6."))
fw_max_parts.default = 6
fw_max_parts.datatype = "range(1,20)"
fw_max_parts:depends("forward_long_mode", "split")
fw_max_parts.rmempty = true

local fw_max_run = s:taboption("forward", Value, "forward_max_per_run", translate("Max Messages per Run"),
	translate("Maximum messages forwarded per sync cycle (per minute) to limit lock duration and cost. Default: 3."))
fw_max_run.default = 3
fw_max_run.datatype = "range(1,100)"
fw_max_run.rmempty = false

local fw_max_hour = s:taboption("forward", Value, "forward_max_per_hour", translate("Hourly Limit"),
	translate("Maximum forwarded messages per hour (0 = unlimited). Default: 30."))
fw_max_hour.default = 30
fw_max_hour.datatype = "range(0,1000)"
fw_max_hour.rmempty = false

local fw_interval = s:taboption("forward", Value, "forward_min_interval", translate("Min Send Interval (s)"),
	translate("Minimum delay in seconds between forwarded messages. Default: 3."))
fw_interval.default = 3
fw_interval.datatype = "range(0,3600)"
fw_interval.rmempty = true

local fw_retry = s:taboption("forward", Value, "forward_retry_max", translate("Max Retry Attempts"),
	translate("Maximum send attempts including the first try. Default: 3. Partially sent multipart messages are never auto-retried to avoid duplicate billing."))
fw_retry.default = 3
fw_retry.datatype = "range(0,20)"
fw_retry.rmempty = true

local fw_backoff = s:taboption("forward", Value, "forward_retry_backoff", translate("Retry Backoff Base (s)"),
	translate("Exponential backoff: retry n waits backoff * 2^(n-1) seconds. Default: 120."))
fw_backoff.default = 120
fw_backoff.datatype = "range(10,86400)"
fw_backoff.rmempty = true

local fw_wait = s:taboption("forward", Value, "forward_merge_wait", translate("Multipart Merge Wait (s)"),
	translate("Maximum seconds to wait for remaining UDH parts before forwarding whatever parts have arrived. Default: 180."))
fw_wait.default = 180
fw_wait.datatype = "range(0,86400)"
fw_wait.rmempty = true

local fw_self = s:taboption("forward", Value, "forward_self_numbers", translate("Additional Own Numbers"),
	translate("Comma-separated numbers used for loop detection (prevents re-forwarding echoed messages)."))
fw_self.rmempty = true

local fw_allow = s:taboption("forward", Value, "forward_allow_senders", translate("Sender Allowlist"),
	translate("Comma-separated keywords; when non-empty, only messages whose sender matches at least one keyword are forwarded."))
fw_allow.rmempty = true

local fw_block = s:taboption("forward", Value, "forward_block_senders", translate("Sender Blocklist"),
	translate("Comma-separated keywords; messages whose sender matches any keyword are never forwarded."))
fw_block.rmempty = true

local fw_dry = s:taboption("forward", Flag, "forward_dry_run", translate("Dry-Run Mode"),
	translate("Log forwarding actions without actually sending SMS; useful for testing rules and templates."))
fw_dry.rmempty = false

local fw_status = s:taboption("forward", DummyValue, "_forward_status", translate("Forwarding Status"))
function fw_status.cfgvalue(self, section)
	local out = luci.util.exec("/usr/bin/sms_local_store forward --status 2>/dev/null") or ""
	out = out:gsub("^%s+", ""):gsub("%s+$", "")
	if out == "" then
		return translate("(Unable to read forwarding status)")
	end
	return out
end

local fw_retry_btn = s:taboption("forward", Button, "_forward_retry", translate("Retry Failed"),
	translate("Re-queue failed forwarding entries and attempt immediately (up to 2 per click; remaining entries are handled by cron to avoid web timeout)."))
fw_retry_btn.inputtitle = translate("Retry Failed Forwards")
fw_retry_btn.inputstyle = "apply"
function fw_retry_btn.write(self, section)
	local out = luci.util.exec("/usr/bin/sms_local_store forward --retry-failed --limit 2 2>&1") or ""
	out = out:gsub("^%s+", ""):gsub("%s+$", "")
	m.message = translate("Forward retry result:") .. " " .. (out ~= "" and out:sub(1, 300) or translate("no output"))
	return true
end

-- One row per known SIM card; stored in config forward 'fwd_<card_id>'
local function add_forward_card_option(row)
	local safe_iccid = row.iccid:gsub("[^%w_%-]", "")
	if safe_iccid == "" then
		safe_iccid = row.section:gsub("^fwd_", "")
	end
	local optname = "forward_target_" .. safe_iccid
	local desc = "ICCID: " .. row.iccid .. ". " .. translate("Leave empty to disable forwarding for this SIM; saved to section") .. " '" .. row.section .. "' in /etc/config/sms_tool. " .. translate("If 'Add Prefix to Phone Number' is enabled in SMS Settings, the configured country prefix is automatically prepended when forwarding non-short numbers without a prefix.")
	if row.enabled == false then
		desc = desc .. " " .. translate("(Currently disabled in UCI with enabled='0'; saving a number will re-enable it)")
	end
	local opt = s:taboption("forward", Value, optname, row.label, desc)
	opt.datatype = "string"
	opt.rmempty = true
	opt.placeholder = translate("Target phone number")

	function opt.cfgvalue(self, section)
		return tostring(m.uci:get("sms_tool", row.section, "target") or "")
	end

	function opt.validate(self, value)
		value = (value or ""):gsub("%s", "")
		if value == "" then
			return value
		end
		if not value:match("^%+?%d+$") or #value < 5 or #value > 20 then
			return nil, translate("Invalid phone number (expected 5-20 digits, optional leading '+')")
		end
		return value
	end

	function opt.write(self, section, value)
		value = (value or ""):gsub("%s", "")
		if value == "" then
			m.uci:delete("sms_tool", row.section)
			return true
		end
		local created = m.uci:section("sms_tool", "forward", row.section)
		if not created then
			return nil
		end
		local saved = m.uci:tset("sms_tool", row.section, {
			iccid = row.iccid,
			target = value,
			enabled = "1",
			note = row.label,
		})
		if not saved then
			return nil
		end
		return true
	end

	function opt.remove(self, section)
		m.uci:delete("sms_tool", row.section)
		return true
	end
end

local fw_rows = build_forward_rows()
for _, row in ipairs(fw_rows) do
	add_forward_card_option(row)
end

return m
