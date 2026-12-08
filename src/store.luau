--!strict
-- Shared per-tab TODO v2 persistence over `tern.kv` + content-addressed image files
-- under `tern.plugin.data .. "/images"`, accessible from both Host and Window VMs.
--
-- Features:
-- - v2 item model: mandatory `title`, optional Markdown `detail`, structured `images`, monotonic `seq`
-- - Safe v1 -> v2 migration with automatic one-time `kv.v1.backup.json` snapshot and read-path v1 fallback
-- - Logical delete into `archive_v2` with restore and permanent delete + refcount image GC
-- - Chronological cross-tab sorting `(created_at, seq, id)` for the All-TODO overview

local sha256 = require("./sha256")

export type Priority = "normal" | "high" | "low"

export type TodoImage = {
	hash: string,
	ext: string,
	mime: string,
	name: string?,
	bytes: number,
	added_at: number,
}

export type TodoItem = {
	id: string,
	seq: number,
	title: string,
	detail: string?,
	images: { TodoImage },
	done: boolean,
	priority: Priority,
	created_at: number,
	updated_at: number,
	done_at: number?,
}

export type ArchivedItem = {
	id: string,
	seq: number,
	title: string,
	detail: string?,
	images: { TodoImage },
	done: boolean,
	priority: Priority,
	created_at: number,
	updated_at: number,
	done_at: number?,
	origin_tab_key: string,
	origin_tab_label: string,
	origin_tab_subtitle: string?,
	archived_at: number,
}

export type TabMeta = {
	key: string,
	tab_id: number,
	window_key: string?,
	session: string?,
	position: number,
	name: string?,
	title: string,
	cwd: string?,
	open: boolean,
	updated_at: number,
}

export type TabSummary = {
	key: string,
	meta: TabMeta?,
	label: string,
	subtitle: string?,
	open: boolean,
	is_current: boolean,
	items: { TodoItem },
	total: number,
	pending: number,
	done: number,
}

export type FlatTodoEntry = {
	tab_key: string,
	tab_id: number?,
	tab_label: string,
	tab_subtitle: string?,
	tab_open: boolean,
	is_current: boolean,
	item: TodoItem,
}

export type OverviewStats = {
	groups: { TabSummary },
	total: number,
	pending: number,
	done: number,
	tabs_with_todos: number,
	closed_with_todos: number,
}

local store = {}

store.BLOCK_KIND = "todo.panel"
store.SCHEMA_VERSION = 2
store.MAX_IMAGE_BYTES = 12 * 1024 * 1024
store.MAX_SVG_BYTES = 256 * 1024

local SCHEMA_KEY = "schema_version"
local TABS_KEY = "tabs_meta_v1"
local ITEMS_V1_PREFIX = "items_v1:"
local ITEMS_V2_PREFIX = "items_v2:"
local ARCHIVE_KEY = "archive_v2"
local SEQ_V1_KEY = "seq_v1"
local SEQ_V2_KEY = "seq_v2"

local function trim(s: string): string
	return (string.gsub(s, "^%s*(.-)%s*$", "%1"))
end

local function trim_detail(s: string?): string?
	if not s then
		return nil
	end
	local normalized = string.gsub(s, "\r\n", "\n")
	normalized = string.gsub(normalized, "\r", "\n")
	-- Keep leading indentation for Markdown lists/code, trim only outer blank lines / trailing whitespace.
	normalized = string.gsub(normalized, "^[ \t]*\n+", "")
	normalized = string.gsub(normalized, "%s+$", "")
	if normalized == "" then
		return nil
	end
	return normalized
end

local function normalize_title(s: string): string
	local single = string.gsub(s, "[\r\n]+", " ")
	return trim(single)
end

-- Splits a multi-line composer draft into `(title, detail?)`:
-- First non-empty line becomes `title`; everything after the first newline becomes Markdown `detail`.
function store.split_draft(draft: string): (string, string?)
	local norm = string.gsub(draft, "\r\n", "\n")
	norm = string.gsub(norm, "\r", "\n")
	-- Drop leading blank lines so accidental empty first line still works gracefully.
	norm = string.gsub(norm, "^[ \t]*\n+", "")
	local nl = string.find(norm, "\n", 1, true)
	if not nl then
		return trim(norm), nil
	end
	local title = trim(string.sub(norm, 1, nl - 1))
	local detail = trim_detail(string.sub(norm, nl + 1))
	return title, detail
end

function store.tab_key(tab_id: number): string
	return "tab:" .. tostring(tab_id)
end

function store.parse_tab_id(key: string): number?
	local raw = string.match(key, "^tab:(.+)$")
	if not raw then
		return nil
	end
	return tonumber(raw)
end

function store.short_cwd(cwd: string?): string?
	if not cwd or cwd == "" then
		return nil
	end
	local home = tern.getenv("HOME")
	if home and home ~= "" then
		if cwd == home then
			return "~"
		elseif string.sub(cwd, 1, #home + 1) == home .. "/" then
			return "~" .. string.sub(cwd, #home + 1)
		end
	end
	return cwd
end

function store.tab_label(meta: TabMeta?, fallback_key: string): string
	if not meta then
		local id = store.parse_tab_id(fallback_key)
		return if id then "标签页 #" .. tostring(id) else "默认待办"
	end
	local base = if meta.name and trim(meta.name) ~= ""
		then trim(meta.name)
		elseif meta.title and trim(meta.title) ~= "" then trim(meta.title)
		else nil
	if not base then
		local scwd = store.short_cwd(meta.cwd)
		if scwd then
			base = string.match(scwd, "([^/]+)$") or scwd
		else
			base = "终端"
		end
	end
	if meta.open then
		if meta.position > 0 then
			return string.format("#%d · %s", meta.position, base)
		end
		return base
	end
	return base
end

function store.tab_subtitle(meta: TabMeta?): string?
	if not meta then
		return nil
	end
	local parts: { string } = {}
	if meta.session and meta.session ~= "" then
		parts[#parts + 1] = meta.session
	end
	local scwd = store.short_cwd(meta.cwd)
	if scwd then
		parts[#parts + 1] = scwd
	end
	if #parts == 0 then
		return nil
	end
	return table.concat(parts, " · ")
end

local function normalize_priority(p: any): Priority
	if p == "high" or p == "low" or p == "normal" then
		return p
	end
	return "normal"
end

local function is_valid_hash(h: any): boolean
	return type(h) == "string" and #h == 64 and string.match(h, "^[0-9a-f]+$") ~= nil
end

local function is_valid_ext(e: any): boolean
	return e == "png" or e == "jpg" or e == "gif" or e == "webp" or e == "svg"
end

local function mime_for_ext(ext: string): string
	if ext == "png" then
		return "image/png"
	elseif ext == "jpg" then
		return "image/jpeg"
	elseif ext == "gif" then
		return "image/gif"
	elseif ext == "webp" then
		return "image/webp"
	elseif ext == "svg" then
		return "image/svg+xml"
	end
	return "application/octet-stream"
end

local function normalize_images(raw: any): { TodoImage }
	local out: { TodoImage } = {}
	if type(raw) ~= "table" then
		return out
	end
	local seen: { [string]: boolean } = {}
	for _, entry in raw :: { any } do
		if type(entry) == "table" and is_valid_hash(entry.hash) and is_valid_ext(entry.ext) then
			if not seen[entry.hash] then
				seen[entry.hash] = true
				out[#out + 1] = {
					hash = entry.hash,
					ext = entry.ext,
					mime = if type(entry.mime) == "string" and entry.mime ~= ""
						then entry.mime
						else mime_for_ext(entry.ext),
					name = if type(entry.name) == "string" and trim(entry.name) ~= ""
						then trim(entry.name)
						else nil,
					bytes = if type(entry.bytes) == "number" and entry.bytes >= 0 then entry.bytes else 0,
					added_at = if type(entry.added_at) == "number" then entry.added_at else 0,
				}
			end
		end
	end
	return out
end

local function parse_seq_from_id(id: string): number?
	local n = string.match(id, "%-(%d+)$")
	if not n then
		return nil
	end
	return tonumber(n)
end

local function normalize_item(entry: any, fallback_seq: number): TodoItem?
	if type(entry) ~= "table" or type(entry.id) ~= "string" or entry.id == "" then
		return nil
	end
	local title: string
	local detail: string? = nil
	if type(entry.title) == "string" then
		title = normalize_title(entry.title)
		if type(entry.detail) == "string" then
			detail = trim_detail(entry.detail)
		end
	elseif type(entry.text) == "string" then
		-- Legacy v1 item conversion
		local t, d = store.split_draft(entry.text)
		title = normalize_title(t)
		detail = d
	else
		return nil
	end
	if title == "" then
		return nil
	end

	local created_at = if type(entry.created_at) == "number" then entry.created_at else 0
	local done_at = if type(entry.done_at) == "number" then entry.done_at else nil
	local updated_at = if type(entry.updated_at) == "number"
		then entry.updated_at
		elseif done_at then done_at
		else created_at
	local seq = if type(entry.seq) == "number" and entry.seq > 0
		then entry.seq
		else (parse_seq_from_id(entry.id) or fallback_seq)

	return {
		id = entry.id,
		seq = seq,
		title = title,
		detail = detail,
		images = normalize_images(entry.images),
		done = entry.done == true,
		priority = normalize_priority(entry.priority),
		created_at = created_at,
		updated_at = updated_at,
		done_at = done_at,
	}
end

local function encode_item(item: TodoItem): { [string]: any }
	return {
		id = item.id,
		seq = item.seq,
		title = item.title,
		detail = item.detail,
		images = tern.json.array(item.images),
		done = item.done,
		priority = item.priority,
		created_at = item.created_at,
		updated_at = item.updated_at,
		done_at = item.done_at,
	}
end

local function encode_archived(item: ArchivedItem): { [string]: any }
	local out = encode_item(item :: any)
	out.origin_tab_key = item.origin_tab_key
	out.origin_tab_label = item.origin_tab_label
	out.origin_tab_subtitle = item.origin_tab_subtitle
	out.archived_at = item.archived_at
	return out
end

local function v2_items_key(tab_key: string): string
	return ITEMS_V2_PREFIX .. tab_key
end

local function v1_items_key(tab_key: string): string
	return ITEMS_V1_PREFIX .. tab_key
end

local function get_schema_version(): number
	local ok, v = pcall(tern.kv.get, SCHEMA_KEY)
	if ok and type(v) == "number" then
		return v
	end
	return 1
end

-- Image format detection from magic bytes (PNG, JPEG, GIF, WebP, SVG).
function store.detect_image_format(bytes: string): (string?, string?)
	local n = #bytes
	if n >= 8 and string.sub(bytes, 1, 8) == "\137PNG\r\n\026\n" then
		return "image/png", "png"
	end
	if n >= 3 and string.byte(bytes, 1) == 0xFF and string.byte(bytes, 2) == 0xD8 and string.byte(bytes, 3) == 0xFF then
		return "image/jpeg", "jpg"
	end
	if n >= 6 then
		local h6 = string.sub(bytes, 1, 6)
		if h6 == "GIF87a" or h6 == "GIF89a" then
			return "image/gif", "gif"
		end
	end
	if n >= 12 and string.sub(bytes, 1, 4) == "RIFF" and string.sub(bytes, 9, 12) == "WEBP" then
		return "image/webp", "webp"
	end
	-- SVG: check head (first 1024 bytes) for `<svg`
	if n >= 4 then
		local head = string.sub(bytes, 1, math.min(n, 1024))
		-- Strip UTF-8 BOM if present
		if string.sub(head, 1, 3) == "\239\187\191" then
			head = string.sub(head, 4)
		end
		local lower = string.lower(trim(head))
		if string.sub(lower, 1, 4) == "<svg" or (string.sub(lower, 1, 5) == "<?xml" and string.find(lower, "<svg", 1, true) ~= nil) then
			return "image/svg+xml", "svg"
		end
	end
	return nil, nil
end

function store.images_dir(): string
	return tern.plugin.data .. "/images"
end

function store.image_path_for(hash: string, ext: string): string?
	if not is_valid_hash(hash) or not is_valid_ext(ext) then
		return nil
	end
	return store.images_dir() .. "/" .. hash .. "." .. ext
end

function store.image_path(img: TodoImage): string?
	return store.image_path_for(img.hash, img.ext)
end

-- Stores raw image bytes under `<data>/images/<sha256>.<ext>` with magic-byte & size validation.
function store.save_image_bytes(bytes: string, name: string?): (TodoImage?, string?)
	if type(bytes) ~= "string" or #bytes == 0 then
		return nil, "图片数据为空"
	end
	local mime, ext = store.detect_image_format(bytes)
	if not mime or not ext then
		return nil, "不支持的图片格式（支持 PNG / JPEG / GIF / WebP / SVG）"
	end
	if ext == "svg" and #bytes > store.MAX_SVG_BYTES then
		return nil, "SVG 图片超过 256 KiB 上限"
	end
	if #bytes > store.MAX_IMAGE_BYTES then
		return nil, "图片超过 12 MiB 上限"
	end

	local native_sha256 = (tern :: any).sha256
	local hash = if type(native_sha256) == "function" then native_sha256(bytes) else sha256.hex(bytes)
	local dir = store.images_dir()
	local ok_dir, dir_err = pcall(tern.fs.mkdir, dir)
	if not ok_dir then
		return nil, "创建图片目录失败：" .. tostring(dir_err)
	end

	local path = dir .. "/" .. hash .. "." .. ext
	if not tern.fs.exists(path) then
		local ok_w, w_err = pcall(tern.fs.write, path, bytes)
		if not ok_w then
			return nil, "写入图片文件失败：" .. tostring(w_err)
		end
	end

	local clean_name = if name and trim(name) ~= "" then trim(name) else nil
	return {
		hash = hash,
		ext = ext,
		mime = mime,
		name = clean_name,
		bytes = #bytes,
		added_at = os.time(),
	}, nil
end

function store.read_image_bytes(img: TodoImage): (string?, string?)
	local path = store.image_path(img)
	if not path then
		return nil, "非法图片引用"
	end
	if not tern.fs.exists(path) then
		return nil, "图片文件不存在"
	end
	local ok, data = pcall(tern.fs.read, path, store.MAX_IMAGE_BYTES)
	if not ok or type(data) ~= "string" then
		return nil, tostring(data)
	end
	return data, nil
end

function store.get_tabs(): { [string]: TabMeta }
	local ok, raw = pcall(tern.kv.get, TABS_KEY)
	if not ok or type(raw) ~= "table" then
		return {}
	end
	local out: { [string]: TabMeta } = {}
	for k, v in raw :: { [string]: any } do
		if type(k) == "string" and type(v) == "table" and type(v.tab_id) == "number" then
			out[k] = {
				key = k,
				tab_id = v.tab_id,
				window_key = if type(v.window_key) == "string" then v.window_key else nil,
				session = if type(v.session) == "string" then v.session else nil,
				position = if type(v.position) == "number" then v.position else 0,
				name = if type(v.name) == "string" and v.name ~= "" then v.name else nil,
				title = if type(v.title) == "string" then v.title else "",
				cwd = if type(v.cwd) == "string" and v.cwd ~= "" then v.cwd else nil,
				open = v.open == true,
				updated_at = if type(v.updated_at) == "number" then v.updated_at else 0,
			}
		end
	end
	return out
end

local function save_tabs(tabs: { [string]: TabMeta })
	tern.kv.set(TABS_KEY, tabs)
end

function store.get_tab_meta(tab_key: string): TabMeta?
	local tabs = store.get_tabs()
	return tabs[tab_key]
end

function store.get_items(tab_key: string): { TodoItem }
	local ok, raw = pcall(tern.kv.get, v2_items_key(tab_key))
	if not ok or type(raw) ~= "table" then
		-- Read-path compatibility before Host finishes v1 -> v2 migration
		if get_schema_version() < store.SCHEMA_VERSION then
			local ok1, raw1 = pcall(tern.kv.get, v1_items_key(tab_key))
			if ok1 and type(raw1) == "table" then
				raw = raw1
			else
				return {}
			end
		else
			return {}
		end
	end
	local out: { TodoItem } = {}
	for idx, entry in raw :: { any } do
		local item = normalize_item(entry, idx)
		if item then
			out[#out + 1] = item
		end
	end
	return out
end

local function save_items(tab_key: string, items: { TodoItem })
	if #items == 0 then
		tern.kv.set(v2_items_key(tab_key), nil)
		local tabs = store.get_tabs()
		local meta = tabs[tab_key]
		if meta and not meta.open then
			tabs[tab_key] = nil
			save_tabs(tabs)
		end
	else
		local encoded: { any } = {}
		for i, it in items do
			encoded[i] = encode_item(it)
		end
		tern.kv.set(v2_items_key(tab_key), tern.json.array(encoded))
		local tabs = store.get_tabs()
		if not tabs[tab_key] then
			local parsed = store.parse_tab_id(tab_key) or 0
			tabs[tab_key] = {
				key = tab_key,
				tab_id = parsed,
				position = 0,
				title = "",
				open = true,
				updated_at = os.time(),
			}
			save_tabs(tabs)
		end
	end
end

function store.get_archive(): { ArchivedItem }
	local ok, raw = pcall(tern.kv.get, ARCHIVE_KEY)
	if not ok or type(raw) ~= "table" then
		return {}
	end
	local out: { ArchivedItem } = {}
	for idx, entry in raw :: { any } do
		local base = normalize_item(entry, idx)
		if base and type(entry) == "table" then
			local otk = if type(entry.origin_tab_key) == "string" and entry.origin_tab_key ~= ""
				then entry.origin_tab_key
				else "default"
			local otl = if type(entry.origin_tab_label) == "string" and entry.origin_tab_label ~= ""
				then entry.origin_tab_label
				else store.tab_label(nil, otk)
			out[#out + 1] = {
				id = base.id,
				seq = base.seq,
				title = base.title,
				detail = base.detail,
				images = base.images,
				done = base.done,
				priority = base.priority,
				created_at = base.created_at,
				updated_at = base.updated_at,
				done_at = base.done_at,
				origin_tab_key = otk,
				origin_tab_label = otl,
				origin_tab_subtitle = if type(entry.origin_tab_subtitle) == "string" and entry.origin_tab_subtitle ~= ""
					then entry.origin_tab_subtitle
					else nil,
				archived_at = if type(entry.archived_at) == "number" then entry.archived_at else base.updated_at,
			}
		end
	end
	return out
end

local function save_archive(items: { ArchivedItem })
	local encoded: { any } = {}
	for i, it in items do
		encoded[i] = encode_archived(it)
	end
	tern.kv.set(ARCHIVE_KEY, tern.json.array(encoded))
end

local function next_seq_and_id(): (number, string)
	local ok, cur = pcall(tern.kv.get, SEQ_V2_KEY)
	local seq = if ok and type(cur) == "number" then cur + 1 else 1
	tern.kv.set(SEQ_V2_KEY, seq)
	return seq, string.format("%d-%d", os.time(), seq)
end

-- Idempotent v1 -> v2 migration with automatic one-time `kv.v1.backup.json` snapshot.
-- Must run in Host context (or when `force_context = true` in tests) to prevent dual-VM races.
function store.migrate_if_needed(force_context: boolean?): (boolean, number)
	if not force_context and tern.context ~= "host" then
		return false, 0
	end
	if get_schema_version() >= store.SCHEMA_VERSION then
		return false, 0
	end

	local kv_path = tern.plugin.data .. "/kv.json"
	local backup_path = tern.plugin.data .. "/kv.v1.backup.json"
	local raw_kv_table: { [string]: any }? = nil

	if tern.fs.exists(kv_path) then
		local ok_r, raw_bytes = pcall(tern.fs.read, kv_path)
		if not ok_r or type(raw_bytes) ~= "string" then
			tern.log.error("todo migration: failed to read kv.json: " .. tostring(raw_bytes))
			return false, 0
		end
		if not tern.fs.exists(backup_path) then
			local ok_b, b_err = pcall(tern.fs.write, backup_path, raw_bytes)
			if not ok_b then
				tern.log.error("todo migration: failed to write backup kv.v1.backup.json: " .. tostring(b_err))
				return false, 0
			end
		end
		local ok_dec, decoded = pcall(tern.json.decode, raw_bytes)
		if ok_dec and type(decoded) == "table" then
			raw_kv_table = decoded
		end
	end

	-- Collect all tab keys that hold v1 items (both from kv.json scan and tabs_meta_v1).
	local v1_tab_keys: { string } = {}
	local seen_tabs: { [string]: boolean } = {}
	if raw_kv_table then
		for k in raw_kv_table do
			if type(k) == "string" then
				local tk = string.match(k, "^items_v1:(.+)$")
				if tk and not seen_tabs[tk] then
					seen_tabs[tk] = true
					v1_tab_keys[#v1_tab_keys + 1] = tk
				end
			end
		end
	end
	for tk in store.get_tabs() do
		if not seen_tabs[tk] then
			local ok1, raw1 = pcall(tern.kv.get, v1_items_key(tk))
			if ok1 and type(raw1) == "table" then
				seen_tabs[tk] = true
				v1_tab_keys[#v1_tab_keys + 1] = tk
			end
		end
	end
	table.sort(v1_tab_keys)

	local max_seq = 0
	local ok_seq1, raw_seq1 = pcall(tern.kv.get, SEQ_V1_KEY)
	if ok_seq1 and type(raw_seq1) == "number" and raw_seq1 > max_seq then
		max_seq = raw_seq1
	end
	local ok_seq2, raw_seq2 = pcall(tern.kv.get, SEQ_V2_KEY)
	if ok_seq2 and type(raw_seq2) == "number" and raw_seq2 > max_seq then
		max_seq = raw_seq2
	end

	-- First pass: inspect all v1 entries to find highest parsed seq so fallback seqs never collide.
	type PendingTab = { tab_key: string, entries: { any } }
	local pending_tabs: { PendingTab } = {}
	for _, tk in v1_tab_keys do
		local ok1, raw1 = pcall(tern.kv.get, v1_items_key(tk))
		if ok1 and type(raw1) == "table" then
			local list = raw1 :: { any }
			pending_tabs[#pending_tabs + 1] = { tab_key = tk, entries = list }
			for _, entry in list do
				if type(entry) == "table" and type(entry.id) == "string" then
					local parsed = parse_seq_from_id(entry.id)
					if parsed and parsed > max_seq then
						max_seq = parsed
					end
				end
			end
		end
	end

	-- Second pass: convert & persist into `items_v2:<tab_key>` (merging with any pre-existing v2 items safely).
	local migrated_count = 0
	for _, pt in pending_tabs do
		local existing_v2 = {}
		local existing_ids: { [string]: boolean } = {}
		local ok2, raw2 = pcall(tern.kv.get, v2_items_key(pt.tab_key))
		if ok2 and type(raw2) == "table" then
			for idx, e2 in raw2 :: { any } do
				local norm2 = normalize_item(e2, idx)
				if norm2 then
					existing_v2[#existing_v2 + 1] = norm2
					existing_ids[norm2.id] = true
					if norm2.seq > max_seq then
						max_seq = norm2.seq
					end
				end
			end
		end

		for _, entry in pt.entries do
			local fallback = max_seq + 1
			local norm = normalize_item(entry, fallback)
			if norm and not existing_ids[norm.id] then
				if norm.seq == fallback then
					max_seq = fallback
				elseif norm.seq > max_seq then
					max_seq = norm.seq
				end
				existing_v2[#existing_v2 + 1] = norm
				existing_ids[norm.id] = true
				migrated_count += 1
			end
		end

		if #existing_v2 > 0 then
			save_items(pt.tab_key, existing_v2)
		end
	end

	tern.kv.set(SEQ_V2_KEY, max_seq)
	local ok_arch, raw_arch = pcall(tern.kv.get, ARCHIVE_KEY)
	if not ok_arch or type(raw_arch) ~= "table" then
		tern.kv.set(ARCHIVE_KEY, tern.json.array({}))
	end
	tern.kv.set(SCHEMA_KEY, store.SCHEMA_VERSION)

	-- Clean up migrated v1 keys (full original snapshot remains preserved in `kv.v1.backup.json`).
	for _, pt in pending_tabs do
		tern.kv.set(v1_items_key(pt.tab_key), nil)
	end
	tern.kv.set(SEQ_V1_KEY, nil)

	tern.log.info(string.format("todo migration: upgraded v1 -> v2 (%d items migrated)", migrated_count))
	return true, migrated_count
end

-- Collects all currently referenced image hashes across active tabs, archive, and optional protected set.
function store.collect_referenced_hashes(protected: { [string]: boolean }?): { [string]: boolean }
	local refs: { [string]: boolean } = {}
	if protected then
		for h, v in protected do
			if v then
				refs[h] = true
			end
		end
	end
	local tabs = store.get_tabs()
	for tk in tabs do
		for _, item in store.get_items(tk) do
			for _, img in item.images do
				refs[img.hash] = true
			end
		end
	end
	for _, arch in store.get_archive() do
		for _, img in arch.images do
			refs[img.hash] = true
		end
	end
	return refs
end

-- Deletes image files for candidate images that are no longer referenced anywhere.
function store.gc_images(candidates: { TodoImage }, protected: { [string]: boolean }?): number
	if #candidates == 0 then
		return 0
	end
	local refs = store.collect_referenced_hashes(protected)
	local removed = 0
	local seen: { [string]: boolean } = {}
	for _, img in candidates do
		if not seen[img.hash] then
			seen[img.hash] = true
			if not refs[img.hash] then
				local path = store.image_path(img)
				if path and tern.fs.exists(path) then
					local ok = pcall(tern.fs.remove, path)
					if ok then
						removed += 1
					end
				end
			end
		end
	end
	return removed
end

function store.sync_window_tabs(window_key: string, live_tabs: { TabMeta })
	local tabs = store.get_tabs()
	local seen: { [string]: boolean } = {}
	local now_s = os.time()
	local changed = false

	for _, incoming in live_tabs do
		seen[incoming.key] = true
		local prev = tabs[incoming.key]
		if
			not prev
			or prev.open ~= true
			or prev.window_key ~= window_key
			or prev.session ~= incoming.session
			or prev.position ~= incoming.position
			or prev.name ~= incoming.name
			or prev.title ~= incoming.title
			or prev.cwd ~= incoming.cwd
		then
			tabs[incoming.key] = {
				key = incoming.key,
				tab_id = incoming.tab_id,
				window_key = window_key,
				session = incoming.session,
				position = incoming.position,
				name = incoming.name,
				title = incoming.title,
				cwd = incoming.cwd,
				open = true,
				updated_at = now_s,
			}
			changed = true
		end
	end

	for k, meta in tabs do
		if not seen[k] and (meta.window_key == window_key or meta.window_key == nil) and meta.open then
			local items = store.get_items(k)
			if #items == 0 then
				tabs[k] = nil
			else
				meta.open = false
				meta.updated_at = now_s
			end
			changed = true
		end
	end

	if changed then
		save_tabs(tabs)
	end
end

function store.mark_tab_closed(tab_id: number)
	local key = store.tab_key(tab_id)
	local tabs = store.get_tabs()
	local meta = tabs[key]
	if not meta then
		return
	end
	local items = store.get_items(key)
	if #items == 0 then
		tabs[key] = nil
	else
		meta.open = false
		meta.updated_at = os.time()
	end
	save_tabs(tabs)
end

function store.get_item(tab_key: string, item_id: string): TodoItem?
	for _, item in store.get_items(tab_key) do
		if item.id == item_id then
			return item
		end
	end
	return nil
end

function store.get_archived_item(item_id: string): ArchivedItem?
	for _, item in store.get_archive() do
		if item.id == item_id then
			return item
		end
	end
	return nil
end

function store.add_item(
	tab_key: string,
	title: string,
	detail: string?,
	images: { TodoImage }?,
	priority: Priority?
): TodoItem?
	local clean_title = normalize_title(title)
	if clean_title == "" then
		return nil
	end
	local clean_detail = trim_detail(detail)
	local clean_images = normalize_images(images)
	local items = store.get_items(tab_key)
	local seq, id = next_seq_and_id()
	local now_s = os.time()
	local item: TodoItem = {
		id = id,
		seq = seq,
		title = clean_title,
		detail = clean_detail,
		images = clean_images,
		done = false,
		priority = priority or "normal",
		created_at = now_s,
		updated_at = now_s,
		done_at = nil,
	}
	-- Insert before the first completed item so active tasks stay at the top of the tab list.
	local insert_at = #items + 1
	for i, existing in items do
		if existing.done then
			insert_at = i
			break
		end
	end
	table.insert(items, insert_at, item)
	save_items(tab_key, items)
	return item
end

function store.restore_item(tab_key: string, item: TodoItem, index: number?)
	local items = store.get_items(tab_key)
	local pos = if index then math.clamp(index, 1, #items + 1) else #items + 1
	table.insert(items, pos, item)
	save_items(tab_key, items)
end

function store.toggle_item(tab_key: string, item_id: string): TodoItem?
	local items = store.get_items(tab_key)
	for _, item in items do
		if item.id == item_id then
			local now_s = os.time()
			item.done = not item.done
			item.done_at = if item.done then now_s else nil
			item.updated_at = now_s
			save_items(tab_key, items)
			return item
		end
	end
	return nil
end

function store.update_item(
	tab_key: string,
	item_id: string,
	title: string,
	detail: string?,
	images: { TodoImage }?,
	protected_hashes: { [string]: boolean }?
): (boolean, TodoItem?)
	local clean_title = normalize_title(title)
	if clean_title == "" then
		return false, nil
	end
	local items = store.get_items(tab_key)
	for _, item in items do
		if item.id == item_id then
			local prev_images = item.images
			item.title = clean_title
			item.detail = trim_detail(detail)
			if images ~= nil then
				item.images = normalize_images(images)
			end
			item.updated_at = os.time()
			save_items(tab_key, items)
			if images ~= nil and #prev_images > 0 then
				store.gc_images(prev_images, protected_hashes)
			end
			return true, item
		end
	end
	return false, nil
end

function store.add_item_image(tab_key: string, item_id: string, img: TodoImage): TodoItem?
	local items = store.get_items(tab_key)
	for _, item in items do
		if item.id == item_id then
			for _, existing in item.images do
				if existing.hash == img.hash then
					return item
				end
			end
			item.images[#item.images + 1] = img
			item.updated_at = os.time()
			save_items(tab_key, items)
			return item
		end
	end
	return nil
end

function store.remove_item_image(
	tab_key: string,
	item_id: string,
	hash: string,
	protected_hashes: { [string]: boolean }?
): boolean
	local items = store.get_items(tab_key)
	for _, item in items do
		if item.id == item_id then
			for i, existing in item.images do
				if existing.hash == hash then
					table.remove(item.images, i)
					item.updated_at = os.time()
					save_items(tab_key, items)
					store.gc_images({ existing }, protected_hashes)
					return true
				end
			end
		end
	end
	return false
end

function store.set_priority(tab_key: string, item_id: string, priority: Priority): boolean
	local items = store.get_items(tab_key)
	for _, item in items do
		if item.id == item_id then
			item.priority = priority
			item.updated_at = os.time()
			save_items(tab_key, items)
			return true
		end
	end
	return false
end

function store.cycle_priority(tab_key: string, item_id: string): Priority?
	local items = store.get_items(tab_key)
	for _, item in items do
		if item.id == item_id then
			local next_p: Priority = if item.priority == "normal"
				then "high"
				elseif item.priority == "high" then "low"
				else "normal"
			item.priority = next_p
			item.updated_at = os.time()
			save_items(tab_key, items)
			return next_p
		end
	end
	return nil
end

-- Logical delete: moves item from active tab bucket into `archive_v2` (preserves images).
function store.archive_item(tab_key: string, item_id: string): (ArchivedItem?, number?)
	local items = store.get_items(tab_key)
	for i, item in items do
		if item.id == item_id then
			local meta = store.get_tab_meta(tab_key)
			local label = store.tab_label(meta, tab_key)
			local subtitle = store.tab_subtitle(meta)
			table.remove(items, i)
			save_items(tab_key, items)

			local archived: ArchivedItem = {
				id = item.id,
				seq = item.seq,
				title = item.title,
				detail = item.detail,
				images = item.images,
				done = item.done,
				priority = item.priority,
				created_at = item.created_at,
				updated_at = item.updated_at,
				done_at = item.done_at,
				origin_tab_key = tab_key,
				origin_tab_label = label,
				origin_tab_subtitle = subtitle,
				archived_at = os.time(),
			}
			local arch_list = store.get_archive()
			table.insert(arch_list, 1, archived)
			save_archive(arch_list)
			return archived, i
		end
	end
	return nil, nil
end

-- Undoes a just-archived item by removing it from `archive_v2` and restoring it to `tab_key` at `index`.
function store.undo_archive(tab_key: string, item_id: string, index: number?): TodoItem?
	local arch_list = store.get_archive()
	for i, arch in arch_list do
		if arch.id == item_id then
			table.remove(arch_list, i)
			save_archive(arch_list)
			local restored: TodoItem = {
				id = arch.id,
				seq = arch.seq,
				title = arch.title,
				detail = arch.detail,
				images = arch.images,
				done = arch.done,
				priority = arch.priority,
				created_at = arch.created_at,
				updated_at = os.time(),
				done_at = arch.done_at,
			}
			store.restore_item(tab_key, restored, index)
			return restored
		end
	end
	return nil
end

-- Restores an archived item to its original tab if still open, otherwise to `fallback_tab_key` (or original key).
-- Returns `(dest_tab_key, restored_item, used_fallback)`.
function store.restore_archived(item_id: string, fallback_tab_key: string?): (string?, TodoItem?, boolean)
	local arch_list = store.get_archive()
	for i, arch in arch_list do
		if arch.id == item_id then
			table.remove(arch_list, i)
			save_archive(arch_list)

			local tabs = store.get_tabs()
			local origin_meta = tabs[arch.origin_tab_key]
			local dest_key = arch.origin_tab_key
			local used_fallback = false
			if (not origin_meta or not origin_meta.open) and fallback_tab_key and fallback_tab_key ~= "" then
				dest_key = fallback_tab_key
				used_fallback = dest_key ~= arch.origin_tab_key
			end

			local restored: TodoItem = {
				id = arch.id,
				seq = arch.seq,
				title = arch.title,
				detail = arch.detail,
				images = arch.images,
				done = arch.done,
				priority = arch.priority,
				created_at = arch.created_at,
				updated_at = os.time(),
				done_at = arch.done_at,
			}
			local dst_items = store.get_items(dest_key)
			local insert_at = #dst_items + 1
			if not restored.done then
				for idx, existing in dst_items do
					if existing.done then
						insert_at = idx
						break
					end
				end
			end
			table.insert(dst_items, insert_at, restored)
			save_items(dest_key, dst_items)
			return dest_key, restored, used_fallback
		end
	end
	return nil, nil, false
end

-- Permanently deletes one archived item and garbage-collects unreferenced image files.
function store.purge_archived(item_id: string, protected_hashes: { [string]: boolean }?): boolean
	local arch_list = store.get_archive()
	for i, arch in arch_list do
		if arch.id == item_id then
			table.remove(arch_list, i)
			save_archive(arch_list)
			if #arch.images > 0 then
				store.gc_images(arch.images, protected_hashes)
			end
			return true
		end
	end
	return false
end

-- Permanently empties the archive and garbage-collects unreferenced image files.
function store.purge_all_archived(protected_hashes: { [string]: boolean }?): number
	local arch_list = store.get_archive()
	local count = #arch_list
	if count == 0 then
		return 0
	end
	local candidates: { TodoImage } = {}
	for _, arch in arch_list do
		for _, img in arch.images do
			candidates[#candidates + 1] = img
		end
	end
	save_archive({})
	if #candidates > 0 then
		store.gc_images(candidates, protected_hashes)
	end
	return count
end

function store.archive_done(tab_key: string): number
	local items = store.get_items(tab_key)
	local kept: { TodoItem } = {}
	local to_archive: { TodoItem } = {}
	for _, item in items do
		if item.done then
			to_archive[#to_archive + 1] = item
		else
			kept[#kept + 1] = item
		end
	end
	if #to_archive == 0 then
		return 0
	end
	local meta = store.get_tab_meta(tab_key)
	local label = store.tab_label(meta, tab_key)
	local subtitle = store.tab_subtitle(meta)
	local now_s = os.time()

	save_items(tab_key, kept)
	local arch_list = store.get_archive()
	for i = #to_archive, 1, -1 do
		local item = to_archive[i]
		table.insert(arch_list, 1, {
			id = item.id,
			seq = item.seq,
			title = item.title,
			detail = item.detail,
			images = item.images,
			done = item.done,
			priority = item.priority,
			created_at = item.created_at,
			updated_at = item.updated_at,
			done_at = item.done_at,
			origin_tab_key = tab_key,
			origin_tab_label = label,
			origin_tab_subtitle = subtitle,
			archived_at = now_s,
		})
	end
	save_archive(arch_list)
	return #to_archive
end

function store.archive_all_done(): number
	local tabs = store.get_tabs()
	local total_archived = 0
	for k in tabs do
		total_archived += store.archive_done(k)
	end
	return total_archived
end

-- Archives all items of a (closed) tab group and removes its closed metadata.
function store.archive_tab_group(tab_key: string): number
	local items = store.get_items(tab_key)
	if #items == 0 then
		local tabs = store.get_tabs()
		local meta = tabs[tab_key]
		if meta and not meta.open then
			tabs[tab_key] = nil
			save_tabs(tabs)
		end
		return 0
	end
	local meta = store.get_tab_meta(tab_key)
	local label = store.tab_label(meta, tab_key)
	local subtitle = store.tab_subtitle(meta)
	local now_s = os.time()

	save_items(tab_key, {})
	local arch_list = store.get_archive()
	for i = #items, 1, -1 do
		local item = items[i]
		table.insert(arch_list, 1, {
			id = item.id,
			seq = item.seq,
			title = item.title,
			detail = item.detail,
			images = item.images,
			done = item.done,
			priority = item.priority,
			created_at = item.created_at,
			updated_at = item.updated_at,
			done_at = item.done_at,
			origin_tab_key = tab_key,
			origin_tab_label = label,
			origin_tab_subtitle = subtitle,
			archived_at = now_s,
		})
	end
	save_archive(arch_list)
	return #items
end

function store.move_item(tab_key: string, item_id: string, delta: number, same_done_only: boolean?): boolean
	local items = store.get_items(tab_key)
	for i, item in items do
		if item.id == item_id then
			local target: number? = nil
			if same_done_only then
				local step = if delta < 0 then -1 else 1
				local j = i + step
				while j >= 1 and j <= #items do
					if items[j].done == item.done then
						target = j
						break
					end
					j += step
				end
			else
				local clamped = math.clamp(i + delta, 1, #items)
				if clamped ~= i then
					target = clamped
				end
			end
			if not target or target == i then
				return false
			end
			table.remove(items, i)
			table.insert(items, target, item)
			save_items(tab_key, items)
			return true
		end
	end
	return false
end

function store.move_item_to_tab(from_key: string, item_id: string, to_key: string): boolean
	if from_key == to_key then
		return false
	end
	local src = store.get_items(from_key)
	local removed: TodoItem? = nil
	for i, item in src do
		if item.id == item_id then
			removed = table.remove(src, i)
			break
		end
	end
	if not removed then
		return false
	end
	save_items(from_key, src)
	store.restore_item(to_key, removed)
	return true
end

function store.adopt_tab_items(from_key: string, to_key: string): number
	if from_key == to_key then
		return 0
	end
	local src = store.get_items(from_key)
	if #src == 0 then
		return 0
	end
	local dst = store.get_items(to_key)
	for _, item in src do
		dst[#dst + 1] = item
	end
	save_items(to_key, dst)
	save_items(from_key, {})
	return #src
end

-- Fast active-only counts for Window status bar & widgets (within 4 ms formatter budget).
function store.tab_counts(tab_key: string): (number, number, number, string?)
	local items = store.get_items(tab_key)
	local total = #items
	local pending = 0
	local done = 0
	local first_pending: string? = nil
	for _, item in items do
		if item.done then
			done += 1
		else
			pending += 1
			if not first_pending then
				first_pending = item.title
			end
		end
	end
	return total, pending, done, first_pending
end

function store.overview(current_tab_key: string?, include_empty_open: boolean?): OverviewStats
	local tabs = store.get_tabs()
	local groups: { TabSummary } = {}
	local total_all = 0
	local pending_all = 0
	local done_all = 0
	local tabs_with_todos = 0
	local closed_with_todos = 0

	if current_tab_key and not tabs[current_tab_key] then
		local items = store.get_items(current_tab_key)
		if #items > 0 or include_empty_open then
			local p_count, d_count = 0, 0
			for _, it in items do
				if it.done then
					d_count += 1
				else
					p_count += 1
				end
			end
			if #items > 0 then
				tabs_with_todos += 1
			end
			total_all += #items
			pending_all += p_count
			done_all += d_count
			groups[#groups + 1] = {
				key = current_tab_key,
				meta = nil,
				label = store.tab_label(nil, current_tab_key),
				subtitle = nil,
				open = true,
				is_current = true,
				items = items,
				total = #items,
				pending = p_count,
				done = d_count,
			}
		end
	end

	for k, meta in tabs do
		local items = store.get_items(k)
		local is_cur = k == current_tab_key
		if #items > 0 or (include_empty_open and meta.open) or is_cur then
			local p_count = 0
			local d_count = 0
			for _, it in items do
				if it.done then
					d_count += 1
				else
					p_count += 1
				end
			end
			if #items > 0 then
				tabs_with_todos += 1
				if not meta.open then
					closed_with_todos += 1
				end
			end
			total_all += #items
			pending_all += p_count
			done_all += d_count
			groups[#groups + 1] = {
				key = k,
				meta = meta,
				label = store.tab_label(meta, k),
				subtitle = store.tab_subtitle(meta),
				open = meta.open,
				is_current = is_cur,
				items = items,
				total = #items,
				pending = p_count,
				done = d_count,
			}
		end
	end

	table.sort(groups, function(a: TabSummary, b: TabSummary): boolean
		if a.open ~= b.open then
			return a.open
		end
		if a.open and b.open then
			local sa = if a.meta and a.meta.session then a.meta.session else ""
			local sb = if b.meta and b.meta.session then b.meta.session else ""
			if sa ~= sb then
				return sa < sb
			end
			local pa = if a.meta and a.meta.position > 0 then a.meta.position else 9999
			local pb = if b.meta and b.meta.position > 0 then b.meta.position else 9999
			if pa ~= pb then
				return pa < pb
			end
		end
		local ua = if a.meta then a.meta.updated_at else 0
		local ub = if b.meta then b.meta.updated_at else 0
		if ua ~= ub then
			return ua > ub
		end
		return a.key < b.key
	end)

	return {
		groups = groups,
		total = total_all,
		pending = pending_all,
		done = done_all,
		tabs_with_todos = tabs_with_todos,
		closed_with_todos = closed_with_todos,
	}
end

-- Returns a sorted copy of `items` according to `mode` ("manual" | "created_desc" | "created_asc")
-- and optional `pin_pending` (uncompleted tasks pinned above completed tasks).
function store.sort_items(
	items: { TodoItem },
	mode: "manual" | "created_desc" | "created_asc",
	pin_pending: boolean?
): { TodoItem }
	local n = #items
	local out: { TodoItem } = table.create(n)
	if n == 0 then
		return out
	end
	local pin = pin_pending == true
	if mode == "manual" and not pin then
		for i, item in items do
			out[i] = item
		end
		return out
	end

	local orig_idx: { [TodoItem]: number } = {}
	for i, item in items do
		out[i] = item
		orig_idx[item] = i
	end

	local asc = mode == "created_asc"
	table.sort(out, function(a: TodoItem, b: TodoItem): boolean
		if pin and a.done ~= b.done then
			return not a.done
		end
		if mode == "manual" then
			return (orig_idx[a] or 0) < (orig_idx[b] or 0)
		end
		if a.created_at ~= b.created_at then
			if asc then
				return a.created_at < b.created_at
			else
				return a.created_at > b.created_at
			end
		end
		if a.seq ~= b.seq then
			if asc then
				return a.seq < b.seq
			else
				return a.seq > b.seq
			end
		end
		if asc then
			return a.id < b.id
		else
			return a.id > b.id
		end
	end)
	return out
end

-- Flattens all active items across tabs sorted strictly by creation order `(created_at, seq, id)`,
-- optionally pinning uncompleted tasks above completed tasks (`pin_pending = true`).
function store.flat_items_by_created(
	overview: OverviewStats,
	order: "asc" | "desc",
	pin_pending: boolean?
): { FlatTodoEntry }
	local out: { FlatTodoEntry } = {}
	for _, grp in overview.groups do
		local tab_id = if grp.meta then grp.meta.tab_id else store.parse_tab_id(grp.key)
		for _, item in grp.items do
			out[#out + 1] = {
				tab_key = grp.key,
				tab_id = tab_id,
				tab_label = grp.label,
				tab_subtitle = grp.subtitle,
				tab_open = grp.open,
				is_current = grp.is_current,
				item = item,
			}
		end
	end
	local asc = order == "asc"
	local pin = pin_pending == true
	table.sort(out, function(a: FlatTodoEntry, b: FlatTodoEntry): boolean
		if pin and a.item.done ~= b.item.done then
			return not a.item.done
		end
		if a.item.created_at ~= b.item.created_at then
			if asc then
				return a.item.created_at < b.item.created_at
			else
				return a.item.created_at > b.item.created_at
			end
		end
		if a.item.seq ~= b.item.seq then
			if asc then
				return a.item.seq < b.item.seq
			else
				return a.item.seq > b.item.seq
			end
		end
		if asc then
			return a.item.id < b.item.id
		else
			return a.item.id > b.item.id
		end
	end)
	return out
end

return store
