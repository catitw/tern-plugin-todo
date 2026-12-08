--!strict
-- Pure Luau SHA-256 implementation (FIPS 180-4) returning 64-char lowercase hex.
-- Produces the same content-addressed blob id that Tern's `cx:blob` returns.

local sha256 = {}

local K: { number } = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local band = bit32.band
local bor = bit32.bor
local bxor = bit32.bxor
local bnot = bit32.bnot
local rrotate = bit32.rrotate
local rshift = bit32.rshift
local lshift = bit32.lshift

function sha256.hex(data: string): string
	local len = #data
	local bit_len = len * 8
	local hi = math.floor(bit_len / 4294967296)
	local lo = bit_len % 4294967296

	local rem = (len + 9) % 64
	local pad_zeros = if rem == 0 then 0 else (64 - rem)
	local total_len = len + 1 + pad_zeros + 8

	local buf = buffer.create(total_len)
	if len > 0 then
		buffer.writestring(buf, 0, data)
	end
	buffer.writeu8(buf, len, 0x80)
	-- Remaining padding bytes are already 0 from buffer.create
	local tail = total_len - 8
	buffer.writeu8(buf, tail, band(rshift(hi, 24), 0xFF))
	buffer.writeu8(buf, tail + 1, band(rshift(hi, 16), 0xFF))
	buffer.writeu8(buf, tail + 2, band(rshift(hi, 8), 0xFF))
	buffer.writeu8(buf, tail + 3, band(hi, 0xFF))
	buffer.writeu8(buf, tail + 4, band(rshift(lo, 24), 0xFF))
	buffer.writeu8(buf, tail + 5, band(rshift(lo, 16), 0xFF))
	buffer.writeu8(buf, tail + 6, band(rshift(lo, 8), 0xFF))
	buffer.writeu8(buf, tail + 7, band(lo, 0xFF))

	local h0 = 0x6a09e667
	local h1 = 0xbb67ae85
	local h2 = 0x3c6ef372
	local h3 = 0xa54ff53a
	local h4 = 0x510e527f
	local h5 = 0x9b05688c
	local h6 = 0x1f83d9ab
	local h7 = 0x5be0cd19

	local w = table.create(64, 0)

	for offset = 0, total_len - 1, 64 do
		for i = 0, 15 do
			local p = offset + i * 4
			local b0 = buffer.readu8(buf, p)
			local b1 = buffer.readu8(buf, p + 1)
			local b2 = buffer.readu8(buf, p + 2)
			local b3 = buffer.readu8(buf, p + 3)
			w[i + 1] = bor(lshift(b0, 24), lshift(b1, 16), lshift(b2, 8), b3)
		end

		for i = 17, 64 do
			local w15 = w[i - 15]
			local s0 = bxor(rrotate(w15, 7), rrotate(w15, 18), rshift(w15, 3))
			local w2 = w[i - 2]
			local s1 = bxor(rrotate(w2, 17), rrotate(w2, 19), rshift(w2, 10))
			w[i] = band(w[i - 16] + s0 + w[i - 7] + s1, 0xFFFFFFFF)
		end

		local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7

		for i = 1, 64 do
			local S1 = bxor(rrotate(e, 6), rrotate(e, 11), rrotate(e, 25))
			local ch = bxor(band(e, f), band(bnot(e), g))
			local temp1 = band(h + S1 + ch + K[i] + w[i], 0xFFFFFFFF)
			local S0 = bxor(rrotate(a, 2), rrotate(a, 13), rrotate(a, 22))
			local maj = bxor(band(a, b), band(a, c), band(b, c))
			local temp2 = band(S0 + maj, 0xFFFFFFFF)

			h = g
			g = f
			f = e
			e = band(d + temp1, 0xFFFFFFFF)
			d = c
			c = b
			b = a
			a = band(temp1 + temp2, 0xFFFFFFFF)
		end

		h0 = band(h0 + a, 0xFFFFFFFF)
		h1 = band(h1 + b, 0xFFFFFFFF)
		h2 = band(h2 + c, 0xFFFFFFFF)
		h3 = band(h3 + d, 0xFFFFFFFF)
		h4 = band(h4 + e, 0xFFFFFFFF)
		h5 = band(h5 + f, 0xFFFFFFFF)
		h6 = band(h6 + g, 0xFFFFFFFF)
		h7 = band(h7 + h, 0xFFFFFFFF)
	end

	return string.format("%08x%08x%08x%08x%08x%08x%08x%08x", h0, h1, h2, h3, h4, h5, h6, h7)
end

return sha256
