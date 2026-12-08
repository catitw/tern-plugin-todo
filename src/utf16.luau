--!strict
-- UTF-16 code unit helpers for Tern `input` / `editor` cursor, selection, and multi-line editing.

local utf16 = {}

function utf16.len(s: string): number
	if s == "" then
		return 0
	end
	if utf8.len(s) == nil then
		return #s
	end
	local units = 0
	for _, cp in utf8.codes(s) do
		units += if cp > 0xFFFF then 2 else 1
	end
	return units
end

function utf16.byte_offset(s: string, target_u16: number): number
	if target_u16 <= 0 or s == "" then
		return 1
	end
	if utf8.len(s) == nil then
		return math.clamp(target_u16 + 1, 1, #s + 1)
	end
	local u16 = 0
	for byte_pos, cp in utf8.codes(s) do
		if u16 >= target_u16 then
			return byte_pos
		end
		local w = if cp > 0xFFFF then 2 else 1
		if u16 + w > target_u16 then
			return byte_pos
		end
		u16 += w
	end
	return #s + 1
end

function utf16.splice(s: string, from_u16: number, to_u16: number, insert: string): (string, number)
	local lo = math.max(0, math.min(from_u16, to_u16))
	local hi = math.max(0, math.max(from_u16, to_u16))
	local b_from = utf16.byte_offset(s, lo)
	local b_to = utf16.byte_offset(s, hi)
	local prefix = string.sub(s, 1, b_from - 1)
	local suffix = string.sub(s, b_to)
	local out = prefix .. insert .. suffix
	return out, utf16.len(prefix) + utf16.len(insert)
end

function utf16.prev_cursor(s: string, cursor_u16: number): number
	local total = utf16.len(s)
	local cur = math.clamp(cursor_u16, 0, total)
	if cur <= 0 then
		return 0
	end
	if utf8.len(s) == nil then
		return math.max(0, cur - 1)
	end
	local u16 = 0
	for _, cp in utf8.codes(s) do
		local next_u16 = u16 + (if cp > 0xFFFF then 2 else 1)
		if next_u16 >= cur then
			return u16
		end
		u16 = next_u16
	end
	return 0
end

function utf16.next_cursor(s: string, cursor_u16: number): number
	if cursor_u16 < 0 then
		cursor_u16 = 0
	end
	if utf8.len(s) == nil then
		return math.min(#s, cursor_u16 + 1)
	end
	local u16 = 0
	for _, cp in utf8.codes(s) do
		local next_u16 = u16 + (if cp > 0xFFFF then 2 else 1)
		if next_u16 > cursor_u16 then
			return next_u16
		end
		u16 = next_u16
	end
	return u16
end

function utf16.first_line_len(s: string): number
	local nl = string.find(s, "\n", 1, true)
	if not nl then
		return utf16.len(s)
	end
	return utf16.len(string.sub(s, 1, nl - 1))
end

-- Returns (line_start_u16, line_end_u16) of the logical line containing `cursor_u16`.
function utf16.line_bounds(s: string, cursor_u16: number): (number, number)
	local total = utf16.len(s)
	local cur = math.clamp(cursor_u16, 0, total)
	local b_cur = utf16.byte_offset(s, cur)

	local b_start = 1
	local search = 1
	while true do
		local nl = string.find(s, "\n", search, true)
		if not nl or nl >= b_cur then
			break
		end
		b_start = nl + 1
		search = nl + 1
	end

	local next_nl = string.find(s, "\n", b_cur, true)
	local b_end = if next_nl then next_nl else (#s + 1)

	local start_u16 = utf16.len(string.sub(s, 1, b_start - 1))
	local end_u16 = start_u16 + utf16.len(string.sub(s, b_start, b_end - 1))
	return start_u16, end_u16
end

-- Moves `cursor_u16` by `delta` logical lines (-1 up, +1 down), preserving UTF-16 column when possible.
-- Returns `(new_cursor_u16, moved_line)`.
function utf16.move_line(s: string, cursor_u16: number, delta: number): (number, boolean)
	local total = utf16.len(s)
	local cur = math.clamp(cursor_u16, 0, total)
	local line_start, line_end = utf16.line_bounds(s, cur)
	local col = cur - line_start

	if delta < 0 then
		if line_start <= 0 then
			return 0, false
		end
		local prev_start, prev_end = utf16.line_bounds(s, line_start - 1)
		return math.min(prev_start + col, prev_end), true
	elseif delta > 0 then
		if line_end >= total then
			return total, false
		end
		local next_start, next_end = utf16.line_bounds(s, line_end + 1)
		return math.min(next_start + col, next_end), true
	end
	return cur, false
end

-- Returns UTF-16 offset of the previous word boundary before `cursor_u16` (for Ctrl+W / Alt+Backspace).
function utf16.prev_word(s: string, cursor_u16: number): number
	local total = utf16.len(s)
	local cur = math.clamp(cursor_u16, 0, total)
	if cur <= 0 then
		return 0
	end
	local b_cur = utf16.byte_offset(s, cur)
	local prefix = string.sub(s, 1, b_cur - 1)
	-- Trim trailing spaces/tabs first (stop at newline if one precedes)
	local p1 = string.gsub(prefix, "[ \t]+$", "")
	if p1 ~= prefix and p1 ~= "" then
		prefix = p1
	end
	if string.sub(prefix, -1) == "\n" then
		return utf16.len(string.sub(prefix, 1, #prefix - 1))
	end
	local trimmed = string.gsub(prefix, "[^%s]+$", "")
	return utf16.len(trimmed)
end

return utf16
