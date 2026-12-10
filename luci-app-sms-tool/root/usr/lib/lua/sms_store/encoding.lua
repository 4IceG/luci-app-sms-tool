-- 3GPP TS 23.038 GSM-7 / UCS-2 encoding, truncation, phone helpers, and pure-Lua SHA-256.

local bit = require("nixio").bit

local M = {}

-- Decode UTF-8 byte string into array of { cp = codepoint, bytes = substring }.
-- Invalid bytes fall back to single-byte replacement codepoints so truncation never splits UTF-8.
function M.utf8_chars(text)
	if type(text) ~= "string" then
		return {}
	end
	local out = {}
	local i = 1
	local len = #text
	while i <= len do
		local b1 = text:byte(i)
		local cp, step
		if b1 < 0x80 then
			cp, step = b1, 1
		elseif b1 >= 0xC2 and b1 <= 0xDF and i + 1 <= len then
			local b2 = text:byte(i + 1)
			if b2 >= 0x80 and b2 <= 0xBF then
				cp = bit.bor(bit.lshift(bit.band(b1, 0x1F), 6), bit.band(b2, 0x3F))
				step = 2
			else
				cp, step = 0xFFFD, 1
			end
		elseif b1 >= 0xE0 and b1 <= 0xEF and i + 2 <= len then
			local b2, b3 = text:byte(i + 1, i + 2)
			if b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF then
				cp = bit.bor(
					bit.lshift(bit.band(b1, 0x0F), 12),
					bit.lshift(bit.band(b2, 0x3F), 6),
					bit.band(b3, 0x3F)
				)
				step = 3
			else
				cp, step = 0xFFFD, 1
			end
		elseif b1 >= 0xF0 and b1 <= 0xF4 and i + 3 <= len then
			local b2, b3, b4 = text:byte(i + 1, i + 3)
			if b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF and b4 >= 0x80 and b4 <= 0xBF then
				cp = bit.bor(
					bit.lshift(bit.band(b1, 0x07), 18),
					bit.lshift(bit.band(b2, 0x3F), 12),
					bit.lshift(bit.band(b3, 0x3F), 6),
					bit.band(b4, 0x3F)
				)
				step = 4
			else
				cp, step = 0xFFFD, 1
			end
		else
			cp, step = 0xFFFD, 1
		end
		out[#out + 1] = { cp = cp, bytes = text:sub(i, i + step - 1) }
		i = i + step
	end
	return out
end

-- Build 3GPP TS 23.038 GSM-7 basic & extension codepoint lookup tables.
local GSM7_BASIC_STR =
	"@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?"
	.. "¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà"
local GSM7_EXT_STR = "^{}\\[~]|€"

local GSM7_BASIC = {}
for _, ch in ipairs(M.utf8_chars(GSM7_BASIC_STR)) do
	GSM7_BASIC[ch.cp] = true
end
local GSM7_EXT = {}
for _, ch in ipairs(M.utf8_chars(GSM7_EXT_STR)) do
	GSM7_EXT[ch.cp] = true
end
M.GSM7_BASIC = GSM7_BASIC
M.GSM7_EXT = GSM7_EXT

-- Return GSM-7 septet length (extension chars = 2 septets), or nil if non-GSM-7.
function M.gsm7_septet_len(text)
	if type(text) ~= "string" then
		return nil
	end
	local total = 0
	for _, ch in ipairs(M.utf8_chars(text)) do
		if GSM7_BASIC[ch.cp] then
			total = total + 1
		elseif GSM7_EXT[ch.cp] then
			total = total + 2
		else
			return nil
		end
	end
	return total
end

function M.is_gsm7_text(text)
	return M.gsm7_septet_len(text) ~= nil
end

local function cp_ucs2_units(cp)
	return cp > 0xFFFF and 2 or 1
end

function M.ucs2_units(text)
	local total = 0
	for _, ch in ipairs(M.utf8_chars(text)) do
		total = total + cp_ucs2_units(ch.cp)
	end
	return total
end

local function truncate_gsm7(text, max_septets, ellipsis)
	ellipsis = ellipsis or "..."
	local total = M.gsm7_septet_len(text)
	if total ~= nil and total <= max_septets then
		return text, false
	end
	local ell_cost = M.gsm7_septet_len(ellipsis) or #ellipsis
	local budget = math.max(0, max_septets - ell_cost)
	local out = {}
	local used = 0
	for _, ch in ipairs(M.utf8_chars(text)) do
		local cost = GSM7_EXT[ch.cp] and 2 or 1
		if used + cost > budget then
			break
		end
		out[#out + 1] = ch.bytes
		used = used + cost
	end
	return table.concat(out) .. ellipsis, true
end

local function truncate_ucs2(text, max_units, ellipsis)
	ellipsis = ellipsis or "…"
	if M.ucs2_units(text) <= max_units then
		return text, false
	end
	local ell_cost = M.ucs2_units(ellipsis)
	local budget = math.max(0, max_units - ell_cost)
	local out = {}
	local used = 0
	for _, ch in ipairs(M.utf8_chars(text)) do
		local cost = cp_ucs2_units(ch.cp)
		if used + cost > budget then
			break
		end
		out[#out + 1] = ch.bytes
		used = used + cost
	end
	return table.concat(out) .. ellipsis, true
end

function M.truncate_for_single_sms(text)
	if M.is_gsm7_text(text) then
		return truncate_gsm7(text, 160, "...")
	end
	return truncate_ucs2(text, 70, "…")
end

function M.truncate_for_max_parts(text, max_parts)
	local parts = math.max(1, math.floor(tonumber(max_parts) or 1))
	if parts == 1 then
		return M.truncate_for_single_sms(text)
	end
	local septets = M.gsm7_septet_len(text)
	if septets ~= nil then
		if septets <= 160 then
			return text, false
		end
		return truncate_gsm7(text, 153 * parts, "...")
	end
	if M.ucs2_units(text) <= 70 then
		return text, false
	end
	return truncate_ucs2(text, 67 * parts, "…")
end

function M.estimate_sms_parts(text)
	local septets = M.gsm7_septet_len(text)
	if septets ~= nil then
		if septets <= 160 then
			return 1
		end
		return math.max(1, math.floor((septets + 152) / 153))
	end
	local units = M.ucs2_units(text)
	if units <= 70 then
		return 1
	end
	return math.max(1, math.floor((units + 66) / 67))
end

function M.split_gsm7_chunks(text, max_septets)
	max_septets = max_septets or 160
	if not text or text == "" then
		return { "" }
	end
	local chunks = {}
	local cur = {}
	local used = 0
	for _, ch in ipairs(M.utf8_chars(text)) do
		local cost = GSM7_EXT[ch.cp] and 2 or 1
		if #cur > 0 and used + cost > max_septets then
			chunks[#chunks + 1] = table.concat(cur)
			cur = { ch.bytes }
			used = cost
		else
			cur[#cur + 1] = ch.bytes
			used = used + cost
		end
	end
	if #cur > 0 then
		chunks[#chunks + 1] = table.concat(cur)
	end
	if #chunks == 0 then
		return { "" }
	end
	return chunks
end

function M.normalize_forward_target(raw)
	local value = tostring(raw or ""):gsub("[%s%-()]", "")
	if value == "" then
		return ""
	end
	if not value:match("^%+?%d+$") then
		return ""
	end
	local digits = value:gsub("^%+", "")
	if #digits < 5 or #digits > 20 then
		return ""
	end
	return value
end

function M.normalize_iccid_key(raw)
	local trimmed = tostring(raw or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if trimmed == "*" then
		return "*"
	end
	return trimmed:gsub("[^0-9A-Za-z]", ""):upper()
end

function M.mask_phone(raw)
	local s = tostring(raw or ""):gsub("^%s+", ""):gsub("%s+$", "")
	local digits = s:gsub("%D", "")
	if #digits >= 7 then
		local prefix = s:sub(1, 1) == "+" and "+" or ""
		return prefix .. digits:sub(1, 3) .. "****" .. digits:sub(-4)
	end
	return s ~= "" and s or "-"
end

function M.phone_variants(raw)
	local out = {}
	local digits = tostring(raw or ""):gsub("%D", "")
	if #digits < 5 then
		return out
	end
	out[digits] = true
	if digits:sub(1, 2) == "00" and #digits > 7 then
		local stripped = digits:sub(3)
		out[stripped] = true
		if stripped:sub(1, 2) == "86" and #stripped == 13 then
			out[stripped:sub(3)] = true
		end
	end
	if digits:sub(1, 2) == "86" and #digits == 13 then
		out[digits:sub(3)] = true
		out["00" .. digits] = true
	end
	if #digits == 11 and digits:sub(1, 1) == "1" then
		out["86" .. digits] = true
		out["0086" .. digits] = true
	end
	return out
end

-- Pure-Lua 5.1 SHA-256 (32-bit masked for both 32-bit and 64-bit nixio.bit).
local SHA256_K = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function u32(x)
	return bit.band(x, 0xffffffff)
end

local function rrot32(x, n)
	x = u32(x)
	local low_mask = (2 ^ n) - 1
	return u32(bit.bor(bit.rshift(x, n), bit.lshift(bit.band(x, low_mask), 32 - n)))
end

function M.sha256_hex(msg)
	msg = tostring(msg or "")
	local orig_len = #msg
	local bit_len = orig_len * 8
	local pad_len = (55 - orig_len) % 64
	local hi = math.floor(bit_len / 4294967296)
	local lo = bit_len % 4294967296
	local padded = msg .. "\128" .. string.rep("\0", pad_len)
		.. string.char(
			bit.band(bit.rshift(hi, 24), 0xff),
			bit.band(bit.rshift(hi, 16), 0xff),
			bit.band(bit.rshift(hi, 8), 0xff),
			bit.band(hi, 0xff),
			bit.band(bit.rshift(lo, 24), 0xff),
			bit.band(bit.rshift(lo, 16), 0xff),
			bit.band(bit.rshift(lo, 8), 0xff),
			bit.band(lo, 0xff)
		)

	local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
	local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
	local w = {}

	for blk = 1, #padded, 64 do
		for i = 0, 15 do
			local off = blk + i * 4
			local b1, b2, b3, b4 = padded:byte(off, off + 3)
			w[i + 1] = b1 * 16777216 + b2 * 65536 + b3 * 256 + b4
		end
		for i = 17, 64 do
			local w15 = w[i - 15]
			local w2 = w[i - 2]
			local s0 = bit.bxor(rrot32(w15, 7), rrot32(w15, 18), bit.rshift(u32(w15), 3))
			local s1 = bit.bxor(rrot32(w2, 17), rrot32(w2, 19), bit.rshift(u32(w2), 10))
			w[i] = (w[i - 16] + s0 + w[i - 7] + s1) % 4294967296
		end

		local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
		for i = 1, 64 do
			local S1 = bit.bxor(rrot32(e, 6), rrot32(e, 11), rrot32(e, 25))
			local ch = bit.bxor(bit.band(e, f), bit.band(bit.bxor(u32(e), 0xffffffff), g))
			local temp1 = (h + S1 + ch + SHA256_K[i] + w[i]) % 4294967296
			local S0 = bit.bxor(rrot32(a, 2), rrot32(a, 13), rrot32(a, 22))
			local maj = bit.bxor(bit.band(a, b), bit.band(a, c), bit.band(b, c))
			local temp2 = (S0 + maj) % 4294967296
			h = g
			g = f
			f = e
			e = (d + temp1) % 4294967296
			d = c
			c = b
			b = a
			a = (temp1 + temp2) % 4294967296
		end

		h0 = (h0 + a) % 4294967296
		h1 = (h1 + b) % 4294967296
		h2 = (h2 + c) % 4294967296
		h3 = (h3 + d) % 4294967296
		h4 = (h4 + e) % 4294967296
		h5 = (h5 + f) % 4294967296
		h6 = (h6 + g) % 4294967296
		h7 = (h7 + h) % 4294967296
	end

	local function hex32(v)
		v = v % 4294967296
		return string.format("%04x%04x", math.floor(v / 65536), v % 65536)
	end
	return hex32(h0) .. hex32(h1) .. hex32(h2) .. hex32(h3)
		.. hex32(h4) .. hex32(h5) .. hex32(h6) .. hex32(h7)
end

function M.state_hash(text)
	return M.sha256_hex(text):sub(1, 16)
end

return M
