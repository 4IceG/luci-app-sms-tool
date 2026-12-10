-- Deterministic JSON encoder/decoder for sms_store (distinguishes empty [] vs {}).

local jsonc = require("luci.jsonc")

local M = {}

local OBJECT_MT = { __json_type = "object" }
local ARRAY_MT = { __json_type = "array" }

function M.object(tbl)
	return setmetatable(tbl or {}, OBJECT_MT)
end

function M.array(tbl)
	return setmetatable(tbl or {}, ARRAY_MT)
end

function M.decode(raw)
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	local ok, res = pcall(jsonc.parse, raw)
	if not ok then
		return nil
	end
	return res
end

local ESCAPE_MAP = {
	['"'] = '\\"',
	['\\'] = '\\\\',
	['\b'] = '\\b',
	['\f'] = '\\f',
	['\n'] = '\\n',
	['\r'] = '\\r',
	['\t'] = '\\t',
}

local function encode_string(s, safe_html)
	local out = s:gsub('[%z\1-\31"\\]', function(c)
		return ESCAPE_MAP[c] or string.format("\\u%04x", c:byte())
	end)
	if safe_html then
		out = out:gsub("</", "<\\/")
		-- Escape U+2028 (E2 80 A8) and U+2029 (E2 80 A9) for safe inline <script> embedding
		out = out:gsub("\226\128\168", "\\u2028"):gsub("\226\128\169", "\\u2029")
	end
	return '"' .. out .. '"'
end

local function is_array_table(tbl)
	local mt = getmetatable(tbl)
	if mt == OBJECT_MT then
		return false
	end
	if mt == ARRAY_MT then
		return true
	end
	local count = 0
	local max_k = 0
	for k in pairs(tbl) do
		if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
			return false
		end
		if k > max_k then
			max_k = k
		end
		count = count + 1
	end
	if count == 0 then
		return true
	end
	return max_k == count
end

local function encode_value(val, pretty, indent, safe_html)
	local tv = type(val)
	if val == nil then
		return "null"
	elseif tv == "boolean" then
		return val and "true" or "false"
	elseif tv == "number" then
		if val ~= val or val == math.huge or val == -math.huge then
			return "null"
		end
		if math.floor(val) == val and math.abs(val) < 9007199254740992 then
			return string.format("%.0f", val)
		end
		return tostring(val)
	elseif tv == "string" then
		return encode_string(val, safe_html)
	elseif tv == "table" then
		if is_array_table(val) then
			local n = #val
			if n == 0 then
				return "[]"
			end
			local parts = {}
			if pretty then
				local next_ind = indent .. "  "
				for i = 1, n do
					parts[i] = next_ind .. encode_value(val[i], true, next_ind, safe_html)
				end
				return "[\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "]"
			else
				for i = 1, n do
					parts[i] = encode_value(val[i], false, "", safe_html)
				end
				return "[" .. table.concat(parts, ",") .. "]"
			end
		else
			local keys = {}
			for k in pairs(val) do
				if type(k) == "string" then
					keys[#keys + 1] = k
				end
			end
			if #keys == 0 then
				return "{}"
			end
			table.sort(keys)
			local parts = {}
			if pretty then
				local next_ind = indent .. "  "
				for i = 1, #keys do
					local k = keys[i]
					parts[i] = next_ind .. encode_string(k, safe_html) .. ": "
						.. encode_value(val[k], true, next_ind, safe_html)
				end
				return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
			else
				for i = 1, #keys do
					local k = keys[i]
					parts[i] = encode_string(k, safe_html) .. ":"
						.. encode_value(val[k], false, "", safe_html)
				end
				return "{" .. table.concat(parts, ",") .. "}"
			end
		end
	end
	return "null"
end

function M.encode(val, pretty)
	return encode_value(val, pretty == true, "", false)
end

function M.encode_safe(val)
	return encode_value(val, false, "", true)
end

return M
