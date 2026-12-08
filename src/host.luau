--!strict
-- Host entry: interactive `todo.panel` block supporting:
-- - Per-tab TODOs ("当前标签页"), All-Tabs overview ("所有 TODO" with grouped & chronological sort),
--   and Logical-Delete Archive ("已归档" with restore & confirmed purge + image GC)
-- - Multi-line soft-wrapping `editor` composer (line 1 = title, lines 2+ = Markdown detail, Shift+Enter newline)
-- - Rich Detail Overlay (`ui.md` Markdown rendering + native zoomable multi-image lightbox + Edit mode)
-- - Bidirectional image clipboard via Window <-> Host bridge (supports both local A & remote B desktops)

local clipboard = require("./clipboard")
local store = require("./store")
local utf16 = require("./utf16")

local ui = tern.ui

-- Run idempotent v1 -> v2 migration once on Host startup (creates `kv.v1.backup.json` first).
do
	local ok, err = pcall(store.migrate_if_needed)
	if not ok then
		tern.log.error("todo: migration error: " .. tostring(err))
	end
end

type ViewMode = "tab" | "all" | "archive"
type FilterMode = "all" | "pending" | "done"
type TabSortMode = "manual" | "created_desc" | "created_asc"
type AllSortMode = "grouped" | "created_desc" | "created_asc"
type Priority = store.Priority
type TodoImage = store.TodoImage
type TodoItem = store.TodoItem
type ArchivedItem = store.ArchivedItem
type TabSummary = store.TabSummary

type TextSnap = {
	text: string,
	cursor: number,
}

type TextBuf = {
	text: string,
	cursor: number,
	anchor: number?,
	undo: { TextSnap },
}

type UndoArchiveEntry = {
	tab_key: string,
	item_id: string,
	title: string,
	index: number,
}

type VisibleItem = {
	ref: string,
	source: "active" | "archive",
	tab_key: string,
	tab_id: number?,
	tab_open: boolean,
	item: TodoItem,
	archived: ArchivedItem?,
}

type DetailState = {
	source: "active" | "archive",
	tab_key: string,
	item_id: string,
	editing: boolean,
	title_buf: TextBuf,
	detail_buf: TextBuf,
	edit_images: { TodoImage },
	active_field: "title" | "detail",
}

type ConfirmState = {
	kind: "purge_one" | "purge_all",
	item_id: string?,
	title: string,
	message: string,
}

type PanelState = {
	cx: BlockCx,
	started_ms: number,
	stopped: boolean,
	tab_key: string,
	composer_tab_key: string?,
	view_mode: ViewMode,
	filter: FilterMode,
	tab_sort: TabSortMode,
	all_sort: AllSortMode,
	pin_pending: boolean,
	selected_ref: string?,
	focus_id: string?,
	draft_buf: TextBuf,
	draft_images: { TodoImage },
	detail: DetailState?,
	confirm: ConfirmState?,
	last_archived: UndoArchiveEntry?,
	sent_blobs: { [string]: string },
}

type ClipReq = {
	req_id: string,
	kind: "paste" | "copy",
	pane: number,
	cx: BlockCx,
	target: "composer" | "detail_view" | "detail_edit" | "item",
	tab_key: string?,
	item_id: string?,
	image: TodoImage?,
	acked: boolean,
	window_key: string?,
	chunks: { [number]: string }?,
	total_chunks: number?,
	received_chunks: number,
	file_name: string?,
	ack_timer: TimerHandle?,
	timeout_timer: TimerHandle?,
	stream_timer: TimerHandle?,
}

local MAX_UNDO = 64
local COPY_CHUNK_CHARS = 12288
local CLIP_ACK_TIMEOUT_MS = 1200
local CLIP_REQ_TIMEOUT_MS = 25000

local open_panels: { [number]: PanelState } = {}
local clip_reqs: { [string]: ClipReq } = {}
local clip_seq = 0

local function with(node: Node, props: { [string]: any }): Node
	local p: { [string]: any } = node.p or {}
	for k, v in props do
		p[k] = v
	end
	node.p = p
	return node
end

local function make_ref(tab_key: string, item_id: string): string
	return tab_key .. "|" .. item_id
end

local function make_archive_ref(item_id: string): string
	return "archive|" .. item_id
end

local function split_ref(ref: string): (string?, string?)
	local sep = string.find(ref, "|", 1, true)
	if not sep then
		return nil, nil
	end
	local tk = string.sub(ref, 1, sep - 1)
	local id = string.sub(ref, sep + 1)
	if tk == "" or id == "" then
		return nil, nil
	end
	return tk, id
end

local function new_buf(initial: string?): TextBuf
	local txt = initial or ""
	return {
		text = txt,
		cursor = utf16.len(txt),
		anchor = nil,
		undo = {},
	}
end

local function buf_push_undo(buf: TextBuf)
	local top = buf.undo[#buf.undo]
	if top and top.text == buf.text and top.cursor == buf.cursor then
		return
	end
	buf.undo[#buf.undo + 1] = { text = buf.text, cursor = buf.cursor }
	if #buf.undo > MAX_UNDO then
		table.remove(buf.undo, 1)
	end
end

local function buf_selection(buf: TextBuf): (number?, number?)
	if buf.anchor ~= nil and buf.anchor ~= buf.cursor then
		return math.min(buf.anchor, buf.cursor), math.max(buf.anchor, buf.cursor)
	end
	return nil, nil
end

local function buf_splice(buf: TextBuf, from_u16: number, to_u16: number, insert: string, single_line: boolean)
	local clean = string.gsub(insert, "\r\n", "\n")
	clean = string.gsub(clean, "\r", "\n")
	if single_line then
		clean = string.gsub(clean, "\n+", " ")
	end
	buf_push_undo(buf)
	buf.text, buf.cursor = utf16.splice(buf.text, from_u16, to_u16, clean)
	buf.anchor = nil
end

local function buf_undo(buf: TextBuf): boolean
	local snap = table.remove(buf.undo)
	if not snap then
		return false
	end
	buf.text = snap.text
	buf.cursor = math.clamp(snap.cursor, 0, utf16.len(snap.text))
	buf.anchor = nil
	return true
end

local function buf_apply_edit_event(buf: TextBuf, ev: UiEvent, single_line: boolean)
	if type(ev.len) == "number" and ev.len == utf16.len(buf.text) then
		local from_pos = if type(ev.from) == "number" then ev.from else buf.cursor
		local to_pos = if type(ev.to) == "number" then ev.to else from_pos
		local txt = if type(ev.text) == "string" then ev.text else ""
		buf_splice(buf, from_pos, to_pos, txt, single_line)
		if type(ev.cursor) == "number" then
			buf.cursor = math.clamp(ev.cursor, 0, utf16.len(buf.text))
		end
	end
end

-- Generic key editing handler for any `TextBuf` (returns true if handled).
local function buf_handle_key(buf: TextBuf, k: Key, single_line: boolean): boolean
	local sel_lo, sel_hi = buf_selection(buf)

	if k.name == "paste" and type(k.text) == "string" then
		local lo = sel_lo or buf.cursor
		local hi = sel_hi or buf.cursor
		buf_splice(buf, lo, hi, k.text, single_line)
		return true
	end

	if (k.ctrl or k.meta) and not k.alt and not k.shift and k.name == "a" then
		local total = utf16.len(buf.text)
		if total > 0 then
			buf.anchor = 0
			buf.cursor = total
			return true
		end
		return false
	end

	if k.ctrl and not k.alt and not k.meta then
		if k.name == "u" then
			local line_start = utf16.line_bounds(buf.text, buf.cursor)
			if buf.cursor > line_start then
				buf_splice(buf, line_start, buf.cursor, "", single_line)
				return true
			elseif buf.cursor > 0 and single_line then
				buf_splice(buf, 0, buf.cursor, "", single_line)
				return true
			end
			return false
		elseif k.name == "k" then
			local _, line_end = utf16.line_bounds(buf.text, buf.cursor)
			if buf.cursor < line_end then
				buf_splice(buf, buf.cursor, line_end, "", single_line)
				return true
			end
			return false
		elseif k.name == "w" then
			if sel_lo and sel_hi then
				buf_splice(buf, sel_lo, sel_hi, "", single_line)
				return true
			end
			if buf.cursor > 0 then
				local prev = utf16.prev_word(buf.text, buf.cursor)
				buf_splice(buf, prev, buf.cursor, "", single_line)
				return true
			end
			return false
		elseif k.name == "e" then
			local _, line_end = utf16.line_bounds(buf.text, buf.cursor)
			buf.cursor = line_end
			buf.anchor = nil
			return true
		end
	end

	if k.name == "backspace" and not k.ctrl and not k.meta then
		if sel_lo and sel_hi then
			buf_splice(buf, sel_lo, sel_hi, "", single_line)
			return true
		end
		if buf.cursor > 0 then
			local prev = if k.alt
				then utf16.prev_word(buf.text, buf.cursor)
				else utf16.prev_cursor(buf.text, buf.cursor)
			buf_splice(buf, prev, buf.cursor, "", single_line)
			return true
		end
		return false
	elseif k.name == "delete" and not k.ctrl and not k.meta then
		if sel_lo and sel_hi then
			buf_splice(buf, sel_lo, sel_hi, "", single_line)
			return true
		end
		local total = utf16.len(buf.text)
		if buf.cursor < total then
			local nxt = utf16.next_cursor(buf.text, buf.cursor)
			buf_splice(buf, buf.cursor, nxt, "", single_line)
			return true
		end
		return false
	elseif k.name == "left" and not k.ctrl and not k.meta then
		if not k.shift and sel_lo then
			buf.cursor = sel_lo
			buf.anchor = nil
			return true
		end
		if k.shift and buf.anchor == nil then
			buf.anchor = buf.cursor
		elseif not k.shift then
			buf.anchor = nil
		end
		buf.cursor = utf16.prev_cursor(buf.text, buf.cursor)
		return true
	elseif k.name == "right" and not k.ctrl and not k.meta then
		if not k.shift and sel_hi then
			buf.cursor = sel_hi
			buf.anchor = nil
			return true
		end
		if k.shift and buf.anchor == nil then
			buf.anchor = buf.cursor
		elseif not k.shift then
			buf.anchor = nil
		end
		buf.cursor = utf16.next_cursor(buf.text, buf.cursor)
		return true
	elseif k.name == "up" and not k.ctrl and not k.meta and not single_line then
		local prev = buf.cursor
		local nxt, moved = utf16.move_line(buf.text, prev, -1)
		if k.shift and buf.anchor == nil then
			buf.anchor = prev
		elseif not k.shift then
			buf.anchor = nil
		end
		buf.cursor = nxt
		return moved or nxt ~= prev
	elseif k.name == "down" and not k.ctrl and not k.meta and not single_line then
		local prev = buf.cursor
		local nxt, moved = utf16.move_line(buf.text, prev, 1)
		if k.shift and buf.anchor == nil then
			buf.anchor = prev
		elseif not k.shift then
			buf.anchor = nil
		end
		buf.cursor = nxt
		return moved or nxt ~= prev
	elseif k.name == "home" then
		local line_start = utf16.line_bounds(buf.text, buf.cursor)
		if k.shift and buf.anchor == nil then
			buf.anchor = buf.cursor
		elseif not k.shift then
			buf.anchor = nil
		end
		buf.cursor = line_start
		return true
	elseif k.name == "end" then
		local _, line_end = utf16.line_bounds(buf.text, buf.cursor)
		if k.shift and buf.anchor == nil then
			buf.anchor = buf.cursor
		elseif not k.shift then
			buf.anchor = nil
		end
		buf.cursor = line_end
		return true
	elseif k.text and k.text ~= "" and not k.ctrl and not k.meta and not k.alt then
		local lo = sel_lo or buf.cursor
		local hi = sel_hi or buf.cursor
		buf_splice(buf, lo, hi, k.text, single_line)
		return true
	end

	return false
end

local function is_paste_image_key(k: Key): boolean
	-- Alt+V (on macOS Option+V can emit "√") or Ctrl/Cmd+Shift+V
	if k.alt and not k.ctrl and not k.meta and (k.name == "v" or k.name == "√" or k.text == "√") then
		return true
	end
	if (k.ctrl or k.meta) and k.shift and not k.alt and k.name == "v" then
		return true
	end
	return false
end

local function format_bytes(n: number): string
	if n >= 1024 * 1024 then
		return string.format("%.1f MB", n / (1024 * 1024))
	elseif n >= 1024 then
		return string.format("%.1f KB", n / 1024)
	end
	return string.format("%d B", n)
end

local function format_time(ts: number): string
	if ts <= 0 then
		return ""
	end
	local ok, formatted = pcall(os.date, "%m-%d %H:%M", ts)
	if ok and type(formatted) == "string" then
		return formatted
	end
	return ""
end

local function format_full_time(ts: number): string
	if ts <= 0 then
		return "-"
	end
	local ok, formatted = pcall(os.date, "%Y-%m-%d %H:%M", ts)
	if ok and type(formatted) == "string" then
		return formatted
	end
	return "-"
end

local function format_item_markdown(item: TodoItem): string
	local parts: { string } = { item.title }
	if item.detail and item.detail ~= "" then
		parts[#parts + 1] = ""
		parts[#parts + 1] = item.detail
	end
	return table.concat(parts, "\n")
end

local function short_preview(s: string, max_chars: number): string
	local one_line = string.gsub(s, "[\r\n]+", " ")
	if utf8.len(one_line) == nil then
		return if #one_line > max_chars then string.sub(one_line, 1, max_chars) .. "…" else one_line
	end
	local count = 0
	for byte_pos in utf8.codes(one_line) do
		count += 1
		if count > max_chars then
			return string.sub(one_line, 1, byte_pos - 1) .. "…"
		end
	end
	return one_line
end

local function prune_panels()
	local alive: { [number]: boolean } = {}
	for _, p in tern.pane.list() do
		alive[p.pane] = true
	end
	local now_ms = tern.now()
	for pane_id, st in open_panels do
		if st.stopped or (not alive[pane_id] and now_ms - st.started_ms > 2000) then
			open_panels[pane_id] = nil
		end
	end
end

local function protected_draft_hashes(): { [string]: boolean }
	prune_panels()
	local hashes: { [string]: boolean } = {}
	for _, st in open_panels do
		if not st.stopped then
			for _, img in st.draft_images do
				hashes[img.hash] = true
			end
			if st.detail and st.detail.editing then
				for _, img in st.detail.edit_images do
					hashes[img.hash] = true
				end
			end
		end
	end
	return hashes
end

local function notify_other_panels(except_pane: number?)
	prune_panels()
	for pane_id, st in open_panels do
		if pane_id ~= except_pane and not st.stopped then
			st.cx:render()
		end
	end
end

local function set_focus(state: PanelState, target: string?, defer: boolean?)
	state.focus_id = target
	local op_target: any = if target then target else tern.json.null
	state.cx:frame({ { "focus", op_target } })
	if defer and target then
		local pane_id = state.cx.pane
		tern.timer(18, function()
			local cur = open_panels[pane_id]
			if cur == state and not state.stopped and state.focus_id == target then
				state.cx:frame({ { "focus", target } })
			end
		end)
	end
end

-- Lazily reads image bytes from host disk and registers the blob once per panel instance
-- so remote desktop, Web, and iOS clients receive image bytes over TSP even after cache eviction.
local function ensure_blob(state: PanelState, img: TodoImage): string?
	local cached = state.sent_blobs[img.hash]
	if cached then
		return cached
	end
	local bytes = store.read_image_bytes(img)
	if not bytes then
		return nil
	end
	local ok, blob_id = pcall(function()
		return state.cx:blob(bytes, img.mime)
	end)
	if ok and type(blob_id) == "string" and blob_id ~= "" then
		state.sent_blobs[img.hash] = blob_id
		return blob_id
	end
	return nil
end

local function item_matches_filter(item: TodoItem, filter: FilterMode): boolean
	if filter == "pending" then
		return not item.done
	elseif filter == "done" then
		return item.done
	end
	return true
end

local function collect_visible(state: PanelState): { VisibleItem }
	local out: { VisibleItem } = {}
	if state.view_mode == "archive" then
		for _, arch in store.get_archive() do
			local meta = store.get_tab_meta(arch.origin_tab_key)
			out[#out + 1] = {
				ref = make_archive_ref(arch.id),
				source = "archive",
				tab_key = arch.origin_tab_key,
				tab_id = if meta then meta.tab_id else store.parse_tab_id(arch.origin_tab_key),
				tab_open = if meta then meta.open else false,
				item = arch :: any,
				archived = arch,
			}
		end
		return out
	end

	if state.view_mode == "tab" then
		local meta = store.get_tab_meta(state.tab_key)
		local tab_id = if meta then meta.tab_id else store.parse_tab_id(state.tab_key)
		local is_open = if meta then meta.open else true
		local ordered = store.sort_items(store.get_items(state.tab_key), state.tab_sort, state.pin_pending)
		for _, item in ordered do
			if item_matches_filter(item, state.filter) then
				out[#out + 1] = {
					ref = make_ref(state.tab_key, item.id),
					source = "active",
					tab_key = state.tab_key,
					tab_id = tab_id,
					tab_open = is_open,
					item = item,
				}
			end
		end
	else
		local ov = store.overview(state.tab_key, false)
		if state.all_sort == "grouped" then
			for _, grp in ov.groups do
				local tab_id = if grp.meta then grp.meta.tab_id else store.parse_tab_id(grp.key)
				local ordered = store.sort_items(grp.items, "manual", state.pin_pending)
				for _, item in ordered do
					if item_matches_filter(item, state.filter) then
						out[#out + 1] = {
							ref = make_ref(grp.key, item.id),
							source = "active",
							tab_key = grp.key,
							tab_id = tab_id,
							tab_open = grp.open,
							item = item,
						}
					end
				end
			end
		else
			local order: "asc" | "desc" = if state.all_sort == "created_asc" then "asc" else "desc"
			for _, entry in store.flat_items_by_created(ov, order, state.pin_pending) do
				if item_matches_filter(entry.item, state.filter) then
					out[#out + 1] = {
						ref = make_ref(entry.tab_key, entry.item.id),
						source = "active",
						tab_key = entry.tab_key,
						tab_id = entry.tab_id,
						tab_open = entry.tab_open,
						item = entry.item,
					}
				end
			end
		end
	end
	return out
end

local function ensure_selection(state: PanelState, visible: { VisibleItem }): VisibleItem?
	if #visible == 0 then
		state.selected_ref = nil
		return nil
	end
	if state.selected_ref then
		for _, v in visible do
			if v.ref == state.selected_ref then
				return v
			end
		end
	end
	state.selected_ref = visible[1].ref
	return visible[1]
end

local function move_selection(state: PanelState, delta: number)
	local visible = collect_visible(state)
	if #visible == 0 then
		state.selected_ref = nil
		return
	end
	local idx = 1
	if state.selected_ref then
		for i, v in visible do
			if v.ref == state.selected_ref then
				idx = i
				break
			end
		end
		idx = math.clamp(idx + delta, 1, #visible)
	else
		idx = if delta < 0 then #visible else 1
	end
	state.selected_ref = visible[idx].ref
end

local function active_composer_target(state: PanelState): string
	if state.view_mode == "all" and state.composer_tab_key then
		return state.composer_tab_key
	end
	return state.tab_key
end

local function copy_images_list(imgs: { TodoImage }): { TodoImage }
	local out: { TodoImage } = {}
	for i, img in imgs do
		out[i] = img
	end
	return out
end

local function open_detail_active(state: PanelState, tab_key: string, item: TodoItem, start_editing: boolean)
	state.selected_ref = make_ref(tab_key, item.id)
	state.detail = {
		source = "active",
		tab_key = tab_key,
		item_id = item.id,
		editing = start_editing,
		title_buf = new_buf(item.title),
		detail_buf = new_buf(item.detail or ""),
		edit_images = copy_images_list(item.images),
		active_field = "title",
	}
	if start_editing then
		set_focus(state, "layer.detail.edit_title", true)
	else
		set_focus(state, nil)
	end
end

local function open_detail_archive(state: PanelState, arch: ArchivedItem)
	state.selected_ref = make_archive_ref(arch.id)
	state.detail = {
		source = "archive",
		tab_key = arch.origin_tab_key,
		item_id = arch.id,
		editing = false,
		title_buf = new_buf(arch.title),
		detail_buf = new_buf(arch.detail or ""),
		edit_images = copy_images_list(arch.images),
		active_field = "title",
	}
	set_focus(state, nil)
end

local function enter_detail_edit(state: PanelState)
	local d = state.detail
	if not d or d.source ~= "active" then
		return
	end
	local item = store.get_item(d.tab_key, d.item_id)
	if not item then
		state.detail = nil
		set_focus(state, nil)
		return
	end
	d.editing = true
	d.title_buf = new_buf(item.title)
	d.detail_buf = new_buf(item.detail or "")
	d.edit_images = copy_images_list(item.images)
	d.active_field = "title"
	set_focus(state, "layer.detail.edit_title", true)
end

local function cancel_detail_edit(state: PanelState)
	local d = state.detail
	if not d or not d.editing then
		return
	end
	local old_edit_imgs = d.edit_images
	d.editing = false
	d.edit_images = {}
	set_focus(state, nil)
	-- GC any newly pasted image that was discarded when cancelling edit
	if #old_edit_imgs > 0 then
		store.gc_images(old_edit_imgs, protected_draft_hashes())
	end
end

local function close_detail(state: PanelState)
	if state.detail and state.detail.editing then
		local old_edit_imgs = state.detail.edit_images
		state.detail = nil
		set_focus(state, nil)
		if #old_edit_imgs > 0 then
			store.gc_images(old_edit_imgs, protected_draft_hashes())
		end
	else
		state.detail = nil
		set_focus(state, nil)
	end
end

local function save_detail_edit(state: PanelState): boolean
	local d = state.detail
	if not d or not d.editing or d.source ~= "active" then
		return false
	end
	local ok, updated = store.update_item(
		d.tab_key,
		d.item_id,
		d.title_buf.text,
		d.detail_buf.text,
		d.edit_images,
		protected_draft_hashes()
	)
	if not ok or not updated then
		state.cx:toast("error", "标题不能为空")
		set_focus(state, "layer.detail.edit_title", true)
		return false
	end
	d.editing = false
	d.edit_images = copy_images_list(updated.images)
	set_focus(state, nil)
	notify_other_panels(state.cx.pane)
	state.cx:open("todo://chrome")
	return true
end

local function submit_composer(state: PanelState)
	local title, detail = store.split_draft(state.draft_buf.text)
	if title == "" then
		if #state.draft_images > 0 then
			state.cx:toast("info", "请先输入待办标题再提交")
		end
		return
	end
	local target_key = active_composer_target(state)
	local created = store.add_item(target_key, title, detail, state.draft_images, "normal")
	if created then
		state.draft_buf = new_buf("")
		state.draft_images = {}
		state.selected_ref = make_ref(target_key, created.id)
		notify_other_panels(state.cx.pane)
		state.cx:open("todo://chrome")
	end
end

local function archive_by_ref(state: PanelState, ref: string)
	local tk, id = split_ref(ref)
	if not tk or not id then
		return
	end
	local visible_before = collect_visible(state)
	local next_sel: string? = nil
	for i, v in visible_before do
		if v.ref == ref then
			if visible_before[i + 1] then
				next_sel = visible_before[i + 1].ref
			elseif visible_before[i - 1] then
				next_sel = visible_before[i - 1].ref
			end
			break
		end
	end
	local archived, idx = store.archive_item(tk, id)
	if archived and idx then
		state.last_archived = {
			tab_key = tk,
			item_id = archived.id,
			title = archived.title,
			index = idx,
		}
		if state.detail and state.detail.source == "active" and state.detail.item_id == id then
			close_detail(state)
		end
		if state.selected_ref == ref then
			state.selected_ref = next_sel
		end
		notify_other_panels(state.cx.pane)
		state.cx:open("todo://chrome")
		state.cx:toast("info", "已归档待办（按 u 可撤销）", archived.title)
	end
end

local function undo_last_archive(state: PanelState): boolean
	local last = state.last_archived
	if not last then
		return false
	end
	local restored = store.undo_archive(last.tab_key, last.item_id, last.index)
	state.last_archived = nil
	if not restored then
		return false
	end
	state.selected_ref = make_ref(last.tab_key, restored.id)
	notify_other_panels(state.cx.pane)
	state.cx:open("todo://chrome")
	state.cx:toast("success", "已撤销归档", restored.title)
	return true
end

local function restore_archived_by_id(state: PanelState, item_id: string)
	local dest_key, restored, used_fallback = store.restore_archived(item_id, state.tab_key)
	if not restored or not dest_key then
		return
	end
	if state.detail and state.detail.source == "archive" and state.detail.item_id == item_id then
		close_detail(state)
	end
	notify_other_panels(state.cx.pane)
	state.cx:open("todo://chrome")
	local msg = if used_fallback then "原标签页已关闭，已恢复到当前标签页" else "已恢复到原标签页"
	state.cx:toast("success", msg, restored.title)
end

-- ============================================================================
-- Clipboard Bridge (Host <-> Desktop Window A/B, with host fallback for paste)
-- ============================================================================

local function cleanup_clip_req(req_id: string)
	local req = clip_reqs[req_id]
	if not req then
		return
	end
	clip_reqs[req_id] = nil
	if req.ack_timer then
		req.ack_timer:cancel()
	end
	if req.timeout_timer then
		req.timeout_timer:cancel()
	end
	if req.stream_timer then
		req.stream_timer:cancel()
	end
end

local function clip_window_opts(req: ClipReq): { window: string? }?
	if req.window_key ~= nil then
		return { window = req.window_key }
	end
	return nil
end

local function reset_clip_timeout(req: ClipReq)
	if req.timeout_timer then
		req.timeout_timer:cancel()
	end
	local req_id = req.req_id
	local is_copy = req.kind == "copy"
	req.timeout_timer = tern.timer(CLIP_REQ_TIMEOUT_MS, function()
		local r = clip_reqs[req_id]
		if r then
			cleanup_clip_req(req_id)
			local st = open_panels[r.pane]
			if st and not st.stopped then
				if is_copy then
					st.cx:toast("error", "复制图片超时", "远程剪贴板写入未完成")
				else
					st.cx:toast("error", "粘贴图片超时", "剪贴板传输未在规定时间内完成")
				end
			end
		end
	end)
end

local function apply_pasted_image(req: ClipReq, bytes: string, file_name: string?, from_fallback: boolean)
	local st = open_panels[req.pane]
	if not st or st.stopped then
		return
	end
	local img, err = store.save_image_bytes(bytes, file_name)
	if not img then
		st.cx:toast("error", "粘贴图片失败", err or "无法保存图片")
		return
	end

	-- Pre-push blob so the thumbnail or detail gallery shows immediately.
	ensure_blob(st, img)

	local attached = false
	if req.target == "composer" then
		local dup = false
		for _, existing in st.draft_images do
			if existing.hash == img.hash then
				dup = true
				break
			end
		end
		if not dup then
			st.draft_images[#st.draft_images + 1] = img
		end
		attached = true
	elseif req.target == "detail_edit" and st.detail and st.detail.editing then
		local dup = false
		for _, existing in st.detail.edit_images do
			if existing.hash == img.hash then
				dup = true
				break
			end
		end
		if not dup then
			st.detail.edit_images[#st.detail.edit_images + 1] = img
		end
		attached = true
	elseif (req.target == "detail_view" or req.target == "item") and req.tab_key and req.item_id then
		local updated = store.add_item_image(req.tab_key, req.item_id, img)
		if updated then
			attached = true
			notify_other_panels(st.cx.pane)
		end
	end

	if attached then
		local label = if img.name then img.name else string.format("%s · %s", string.upper(img.ext), format_bytes(img.bytes))
		local heading = if from_fallback then "已粘贴宿主机剪贴板图片" else "已粘贴图片"
		st.cx:toast("success", heading, label)
		st.cx:render()
	else
		store.gc_images({ img }, protected_draft_hashes())
		st.cx:toast("info", "粘贴目标已关闭，图片未附加")
	end
end

local function start_paste_image(
	state: PanelState,
	target: "composer" | "detail_view" | "detail_edit" | "item",
	tab_key: string?,
	item_id: string?,
	ev_window: string?
)
	clip_seq += 1
	local req_id = string.format("p%d_%d", os.time(), clip_seq)
	local req: ClipReq = {
		req_id = req_id,
		kind = "paste",
		pane = state.cx.pane,
		cx = state.cx,
		target = target,
		tab_key = tab_key,
		item_id = item_id,
		image = nil,
		acked = false,
		window_key = ev_window,
		chunks = nil,
		total_chunks = nil,
		received_chunks = 0,
		file_name = nil,
		ack_timer = nil,
		timeout_timer = nil,
		stream_timer = nil,
	}
	clip_reqs[req_id] = req

	reset_clip_timeout(req)

	-- If no desktop `window.luau` ACKs within CLIP_ACK_TIMEOUT_MS (e.g. Web/iOS client), fallback to host clipboard.
	req.ack_timer = tern.timer(CLIP_ACK_TIMEOUT_MS, function()
		local r = clip_reqs[req_id]
		if not r or r.acked then
			return
		end
		cleanup_clip_req(req_id)
		local st = open_panels[r.pane]
		if not st or st.stopped then
			return
		end
		if tern.runtime.os == "ios" then
			st.cx:toast("info", "当前客户端暂不支持剪贴板图片粘贴")
			return
		end
		clipboard.read_image(function(bytes: string?, file_name: string?, err: string?)
			if not bytes then
				st.cx:toast("info", "粘贴图片失败", err or "未检测到桌面剪贴板桥接，且宿主机剪贴板无图片")
				return
			end
			apply_pasted_image(r, bytes, file_name, true)
		end)
	end)

	-- Called directly inside event/key: nil opts routes strictly to the sending window connection.
	state.cx:open("todo://clip/paste/" .. req_id)
end

local function start_copy_image(state: PanelState, img: TodoImage, ev_window: string?)
	local path = store.image_path(img)
	if not path or not tern.fs.exists(path) then
		state.cx:toast("error", "复制图片失败", "宿主机上找不到图片文件")
		return
	end

	clip_seq += 1
	local req_id = string.format("c%d_%d", os.time(), clip_seq)
	local req: ClipReq = {
		req_id = req_id,
		kind = "copy",
		pane = state.cx.pane,
		cx = state.cx,
		target = "detail_view",
		tab_key = nil,
		item_id = nil,
		image = img,
		acked = false,
		window_key = ev_window,
		chunks = nil,
		total_chunks = nil,
		received_chunks = 0,
		file_name = nil,
		ack_timer = nil,
		timeout_timer = nil,
		stream_timer = nil,
	}
	clip_reqs[req_id] = req

	reset_clip_timeout(req)

	req.ack_timer = tern.timer(CLIP_ACK_TIMEOUT_MS, function()
		local r = clip_reqs[req_id]
		if not r or r.acked then
			return
		end
		cleanup_clip_req(req_id)
		local st = open_panels[r.pane]
		if st and not st.stopped then
			st.cx:toast("info", "当前客户端未启用桌面剪贴板桥接", "请点击图片放大后直接保存或复制")
		end
	end)

	-- Called directly inside event/key: nil opts routes strictly to the sending window connection.
	state.cx:open(string.format("todo://clip/copy/%s/%s/%s", req_id, img.hash, img.ext))
end

local function stream_copy_chunks_to_window(req: ClipReq)
	local img = req.image
	if not img then
		cleanup_clip_req(req.req_id)
		return
	end
	local bytes, err = store.read_image_bytes(img)
	if not bytes then
		local st = open_panels[req.pane]
		if st and not st.stopped then
			st.cx:toast("error", "复制图片失败", err or "无法读取原图")
		end
		req.cx:open("todo://clip/copy_abort/" .. req.req_id)
		cleanup_clip_req(req.req_id)
		return
	end

	local b64 = tern.base64.encode(bytes, { url = true })
	local total = math.max(1, math.ceil(#b64 / COPY_CHUNK_CHARS))
	local idx = 1

	local function send_next(from_event: boolean)
		local cur = clip_reqs[req.req_id]
		if not cur then
			return
		end
		local st = open_panels[cur.pane]
		if not st or st.stopped then
			cleanup_clip_req(req.req_id)
			return
		end
		reset_clip_timeout(cur)
		local start_pos = (idx - 1) * COPY_CHUNK_CHARS + 1
		local chunk = string.sub(b64, start_pos, start_pos + COPY_CHUNK_CHARS - 1)
		local opts = if from_event then nil else clip_window_opts(cur)
		st.cx:open(string.format("todo://clip/chunk/%s/%d/%d/%s", cur.req_id, idx, total, chunk), opts)
		idx += 1
		if idx <= total then
			cur.stream_timer = tern.timer(4, function()
				send_next(false)
			end)
		else
			cur.stream_timer = nil
		end
	end

	send_next(true)
end

local function handle_clip_bridge_action(state: PanelState, act: string, val: any, ev_window: string?): boolean
	if type(val) ~= "table" or type(val.req_id) ~= "string" then
		return false
	end
	local req_id = val.req_id
	local req = clip_reqs[req_id]

	if act == "clip_ack" then
		if req then
			req.acked = true
			-- Always trust THIS host daemon's `ev.window`, never the remote window's local `cx:window_key()`.
			if type(ev_window) == "string" then
				req.window_key = ev_window
			end
			if req.ack_timer then
				req.ack_timer:cancel()
				req.ack_timer = nil
			end
			reset_clip_timeout(req)
		end
		return true
	elseif act == "clip_paste_err" then
		if req then
			cleanup_clip_req(req_id)
			local msg = if type(val.error) == "string" and val.error ~= "" then val.error else "剪贴板中没有图片"
			state.cx:toast("info", "粘贴图片失败", msg)
		end
		return true
	elseif act == "clip_paste_ready" then
		if not req then
			return true
		end
		req.acked = true
		if type(ev_window) == "string" then
			req.window_key = ev_window
		end
		if req.ack_timer then
			req.ack_timer:cancel()
			req.ack_timer = nil
		end
		local tmp_path = if type(val.path) == "string" then val.path else nil
		local fname = if type(val.name) == "string" and val.name ~= "" then val.name else nil
		req.file_name = fname

		-- Fast path (same machine A): temp file written by window.luau is directly readable on host.
		if tmp_path and tern.fs.exists(tmp_path) then
			local ok_r, bytes_or_err = pcall(tern.fs.read, tmp_path, store.MAX_IMAGE_BYTES)
			pcall(tern.fs.remove, tmp_path)
			state.cx:open("todo://clip/paste_done/" .. req_id)
			cleanup_clip_req(req_id)
			if not ok_r or type(bytes_or_err) ~= "string" or #bytes_or_err == 0 then
				local err_s = if type(bytes_or_err) == "string" then bytes_or_err else "读取图片失败"
				if string.find(err_s, "large", 1, true) or string.find(err_s, "limit", 1, true) then
					err_s = "图片超过 12 MiB 上限"
				end
				state.cx:toast("error", "粘贴图片失败", err_s)
				return true
			end
			apply_pasted_image(req, bytes_or_err, fname, false)
			return true
		end

		-- Remote desktop B path: ask the exact sending window to stream base64 chunks back over pane events.
		req.chunks = {}
		req.received_chunks = 0
		reset_clip_timeout(req)
		state.cx:open("todo://clip/paste_stream/" .. req_id)
		return true
	elseif act == "clip_paste_chunk" then
		if not req then
			return true
		end
		local seq_n = val.seq
		local total_n = val.total
		local data = val.data
		if type(seq_n) ~= "number" or type(total_n) ~= "number" or type(data) ~= "string" or total_n < 1 then
			cleanup_clip_req(req_id)
			state.cx:toast("error", "粘贴图片失败", "收到无效的图片数据分片")
			return true
		end
		if type(val.name) == "string" and val.name ~= "" then
			req.file_name = val.name
		end
		reset_clip_timeout(req)
		local chunks = req.chunks or {}
		req.chunks = chunks
		req.total_chunks = total_n
		if chunks[seq_n] == nil then
			chunks[seq_n] = data
			req.received_chunks += 1
		end
		if req.received_chunks >= total_n then
			local ordered: { string } = table.create(total_n)
			for i = 1, total_n do
				local part = chunks[i]
				if not part then
					cleanup_clip_req(req_id)
					state.cx:toast("error", "粘贴图片失败", "图片传输分片缺失")
					return true
				end
				ordered[i] = part
			end
			local fname = req.file_name
			cleanup_clip_req(req_id)
			local ok_dec, raw_bytes = pcall(tern.base64.decode, table.concat(ordered))
			if not ok_dec or type(raw_bytes) ~= "string" then
				state.cx:toast("error", "粘贴图片失败", "图片解码失败")
				return true
			end
			apply_pasted_image(req, raw_bytes, fname, false)
		end
		return true
	elseif act == "clip_copy_need_chunks" then
		if req then
			req.acked = true
			if type(ev_window) == "string" then
				req.window_key = ev_window
			end
			if req.ack_timer then
				req.ack_timer:cancel()
				req.ack_timer = nil
			end
			reset_clip_timeout(req)
			stream_copy_chunks_to_window(req)
		end
		return true
	elseif act == "clip_copy_done" then
		if req then
			local remote = val.remote == true
			cleanup_clip_req(req_id)
			state.cx:toast(
				"success",
				if remote then "已复制图片到本机剪贴板" else "已复制图片到剪贴板"
			)
		end
		return true
	elseif act == "clip_copy_err" then
		if req then
			cleanup_clip_req(req_id)
			local msg = if type(val.error) == "string" and val.error ~= "" then val.error else "写入剪贴板失败"
			state.cx:toast("error", "复制图片失败", msg)
		end
		return true
	end

	return false
end

-- ============================================================================
-- View Builders
-- ============================================================================

local HOVERCARD_MAX_LINES = 14
local HOVERCARD_MAX_CHARS = 800
local HOVERCARD_LONG_TITLE_UNITS = 34

local function should_show_hovercard(title: string, detail: string?, img_count: number): boolean
	if detail and detail ~= "" then
		return true
	end
	if img_count > 0 then
		return true
	end
	if utf16.len(title) >= HOVERCARD_LONG_TITLE_UNITS or #title >= 72 then
		return true
	end
	return false
end

local function truncate_markdown_preview(md: string, max_chars: number, max_lines: number): (string, boolean)
	local lines: { string } = {}
	local total_chars = 0
	local truncated = false
	local fence_open = false
	local pos = 1
	local n = #md

	while pos <= n do
		local nl = string.find(md, "\n", pos, true)
		local line = if nl then string.sub(md, pos, nl - 1) else string.sub(md, pos)
		if #lines >= max_lines then
			truncated = true
			break
		end
		local line_chars = utf8.len(line) or #line
		if total_chars + line_chars > max_chars then
			local remain = max_chars - total_chars
			if remain > 16 then
				lines[#lines + 1] = short_preview(line, remain)
			end
			truncated = true
			break
		end
		if string.match(line, "^%s*```") then
			fence_open = not fence_open
		end
		lines[#lines + 1] = line
		total_chars += line_chars + 1
		if not nl then
			break
		end
		pos = nl + 1
	end

	local out = table.concat(lines, "\n")
	if fence_open then
		out ..= "\n```"
	end
	return out, truncated
end

local function build_item_hovercard(
	title: string,
	detail: string?,
	img_count: number,
	done: boolean,
	priority: Priority,
	created_at: number,
	extra_meta: string?
): Node?
	if not should_show_hovercard(title, detail, img_count) then
		return nil
	end
	local safe_title = string.gsub(title, "[\r\n]+", " ")
	local blocks: { string } = { "### " .. safe_title }

	local meta: { string } = {}
	meta[#meta + 1] = if done then "已完成" else "待办"
	if not done then
		if priority == "high" then
			meta[#meta + 1] = "紧急"
		elseif priority == "low" then
			meta[#meta + 1] = "低优先级"
		end
	end
	if created_at > 0 then
		meta[#meta + 1] = "创建于 " .. format_full_time(created_at)
	end
	if extra_meta and extra_meta ~= "" then
		meta[#meta + 1] = extra_meta
	end
	if img_count > 0 then
		meta[#meta + 1] = string.format("含 %d 张图片（点击打开灯箱查看）", img_count)
	end
	blocks[#blocks + 1] = "> " .. table.concat(meta, " · ")

	if detail and detail ~= "" then
		local body, was_cut = truncate_markdown_preview(detail, HOVERCARD_MAX_CHARS, HOVERCARD_MAX_LINES)
		if body ~= "" then
			blocks[#blocks + 1] = body
		end
		if was_cut then
			blocks[#blocks + 1] = "*… 内容较长，双击或按 Enter 查看完整详情*"
		end
	end

	return ui.node("md", { text = table.concat(blocks, "\n\n") })
end

local function build_pin_pending_btn(state: PanelState): Node
	return ui.button("未完成置顶", {
		key = "pin_pending_btn",
		icon = "pin",
		variant = if state.pin_pending then "primary" else "quiet",
		size = "sm",
		title = if state.pin_pending
			then "已开启未完成置顶，可与时间排序叠加（点击关闭，快捷键 t）"
			else "点击开启未完成置顶，可与时间排序叠加（快捷键 t）",
		actions = { click = "toggle_pin_pending" },
	})
end
local function build_item_row(
	state: PanelState,
	tab_key: string,
	item: TodoItem,
	tab_id: number?,
	tab_open: boolean,
	opts: { show_tab_chip: boolean?, tab_label: string?, show_time: boolean?, allow_reorder: boolean? }?
): Node
	local ref = make_ref(tab_key, item.id)
	local is_selected = state.selected_ref == ref
	local show_tab_chip = if opts and opts.show_tab_chip then true else false
	local show_time = if opts and opts.show_time then true else false
	local allow_reorder = if opts and opts.allow_reorder == false then false else true

	local row_role = "todo-item"
	if is_selected then
		row_role ..= " todo-item--selected"
	end
	if item.done then
		row_role ..= " todo-item--done"
	end

	local menu_items: { any } = {
		{
			id = "open_detail=" .. ref,
			label = "查看详情",
			icon = "eye",
			keys = "enter",
		},
		{
			id = "edit=" .. ref,
			label = "编辑标题与详情",
			icon = "pen",
			keys = "e",
		},
		{
			id = "paste_img_item=" .. ref,
			label = "粘贴剪贴板图片",
			icon = "image",
		},
		"-",
		{
			id = "toggle=" .. ref,
			label = if item.done then "标记为未完成" else "标记为已完成",
			icon = "check",
			keys = "space",
		},
		"-",
		{
			id = "prio_high=" .. ref,
			label = "高优先级",
			radio = "prio",
			checked = item.priority == "high",
		},
		{
			id = "prio_normal=" .. ref,
			label = "普通优先级",
			radio = "prio",
			checked = item.priority == "normal",
		},
		{
			id = "prio_low=" .. ref,
			label = "低优先级",
			radio = "prio",
			checked = item.priority == "low",
		},
	}

	if allow_reorder then
		menu_items[#menu_items + 1] = "-"
		menu_items[#menu_items + 1] = {
			id = "move_up=" .. ref,
			label = "上移",
			icon = "arrow-up",
			keys = "K",
		}
		menu_items[#menu_items + 1] = {
			id = "move_down=" .. ref,
			label = "下移",
			icon = "arrow-down",
			keys = "J",
		}
	end

	menu_items[#menu_items + 1] = {
		id = "copy_text=" .. ref,
		label = "复制内容 (Markdown)",
		icon = "copy",
	}

	if state.view_mode == "all" then
		if tab_open and tab_id and tab_key ~= state.tab_key then
			menu_items[#menu_items + 1] = "-"
			menu_items[#menu_items + 1] = {
				id = "jump=" .. tostring(tab_id),
				label = "跳转到该标签页",
				icon = "open",
				keys = "g",
			}
		end
		if tab_key ~= state.tab_key then
			menu_items[#menu_items + 1] = {
				id = "move_here=" .. ref,
				label = "移至当前标签页",
				icon = "forward",
			}
		end
	end

	menu_items[#menu_items + 1] = "-"
	menu_items[#menu_items + 1] = {
		id = "archive=" .. ref,
		label = "归档待办",
		icon = "inbox",
		keys = "d",
		danger = true,
	}

	local checkbox = ui.el("input", {
		key = "chk",
		class = "todo-checkbox",
		type = "checkbox",
		name = "chk_" .. ref,
		value = ref,
		checked = item.done,
		title = if item.done then "标记为未完成" else "标记为已完成",
	})

	local text_style: string? = nil
	if item.done then
		text_style = "muted"
	elseif item.priority == "high" then
		text_style = "strong"
	end

	local label_col_children: { Node } = {
		ui.text({ ui.span(item.title, text_style) }),
	}

	-- Secondary compact meta strip when item has detail, images, or flat-view tab/time context
	local meta_nodes: { Node } = {}
	if show_tab_chip and opts and opts.tab_label then
		local chip_tone = if tab_key == state.tab_key then "accent" elseif not tab_open then "warning" else "muted"
		local chip_props: { [string]: any } = {
			key = "tab_chip",
			title = if tab_open and tab_id then "点击跳转到标签页：" .. opts.tab_label else opts.tab_label,
		}
		if tab_open and tab_id and tab_key ~= state.tab_key then
			chip_props.actions = { click = "jump=" .. tostring(tab_id) }
		end
		meta_nodes[#meta_nodes + 1] = with(ui.badge(opts.tab_label, chip_tone), chip_props)
	end
	if item.detail and item.detail ~= "" then
		meta_nodes[#meta_nodes + 1] = ui.node("row", {
			key = "has_detail",
			gap = "xs",
			align = "center",
			role = "todo-meta-pill",
		}, {
			ui.node("icon", { name = "note", tone = "muted" }),
			ui.text({ ui.span("详情", "muted") }),
		})
	end
	if #item.images > 0 then
		meta_nodes[#meta_nodes + 1] = ui.node("row", {
			key = "has_imgs",
			gap = "xs",
			align = "center",
			role = "todo-meta-pill",
		}, {
			ui.node("icon", { name = "image", tone = "accent" }),
			ui.text({ ui.span(tostring(#item.images), "muted num") }),
		})
	end
	if show_time and item.created_at > 0 then
		meta_nodes[#meta_nodes + 1] = ui.text({ ui.span(format_time(item.created_at), "muted num") })
	end

	if #meta_nodes > 0 then
		label_col_children[#label_col_children + 1] = ui.node("row", {
			key = "meta_row",
			gap = "xs",
			align = "center",
			wrap = true,
			role = "todo-item-meta",
		}, meta_nodes)
	end

	local extra_meta = if show_tab_chip and opts and opts.tab_label then "来自 " .. opts.tab_label else nil
	local hc = build_item_hovercard(
		item.title,
		item.detail,
		#item.images,
		item.done,
		item.priority,
		item.created_at,
		extra_meta
	)

	local text_box = ui.node("col", {
		key = "label",
		grow = 1,
		gap = "xs",
		role = "todo-item-label",
		title = "单击选中 · 双击或按 Enter 查看详情",
		hovercard = hc,
		actions = {
			click = "select=" .. ref,
			dblclick = "open_detail=" .. ref,
			menu = menu_items,
		},
	}, label_col_children)
	local trailing: { Node } = {}
	if item.priority == "high" and not item.done then
		trailing[#trailing + 1] = with(ui.badge("紧急", "error"), {
			key = "prio",
			title = "点击切换优先级 (p)",
			actions = { click = "prio=" .. ref },
		})
	elseif item.priority == "low" and not item.done then
		trailing[#trailing + 1] = with(ui.badge("低", "muted"), {
			key = "prio",
			title = "点击切换优先级 (p)",
			actions = { click = "prio=" .. ref },
		})
	end

	trailing[#trailing + 1] = ui.button("", {
		key = "detail_btn",
		icon = "eye",
		variant = "quiet",
		size = "sm",
		role = "todo-row-act",
		title = "查看详情 (Enter)",
		actions = { click = "open_detail=" .. ref },
	})
	trailing[#trailing + 1] = ui.button("", {
		key = "edit_btn",
		icon = "pen",
		variant = "quiet",
		size = "sm",
		role = "todo-row-act",
		title = "编辑 (e)",
		actions = { click = "edit=" .. ref },
	})
	trailing[#trailing + 1] = ui.button("", {
		key = "arch_btn",
		icon = "inbox",
		variant = "quiet",
		size = "sm",
		role = "todo-row-act",
		title = "归档 (d)",
		actions = { click = "archive=" .. ref },
	})

	return ui.node("row", {
		key = "item_" .. tab_key .. "_" .. item.id,
		motionKey = ref,
		gap = "sm",
		align = "center",
		role = row_role,
		actions = { menu = menu_items },
	}, {
		checkbox,
		text_box,
		ui.node("row", {
			key = "acts",
			gap = "xs",
			align = "center",
			basis = "content",
			role = "todo-row-acts",
		}, trailing),
	})
end

local function render_tab_view(state: PanelState, cur_meta: store.TabMeta?): { Node }
	local items = store.get_items(state.tab_key)
	local total = #items
	local done = 0
	for _, it in items do
		if it.done then
			done += 1
		end
	end
	local pending = total - done

	local parts: { Node } = {}

	local tab_label = store.tab_label(cur_meta, state.tab_key)
	local subtitle = store.tab_subtitle(cur_meta)

	local tab_head_children: { Node } = {
		ui.node("row", { key = "title_row", gap = "xs", align = "center" }, {
			ui.node("icon", { name = "tabs-h", tone = "accent" }),
			ui.text({ ui.span(tab_label, "strong") }),
			ui.badge(string.format("%d 待办", pending), if pending > 0 then "accent" else "success"),
		}),
	}
	if subtitle then
		tab_head_children[#tab_head_children + 1] = ui.text({ ui.span(subtitle, "muted mono") })
	end

	parts[#parts + 1] = ui.node("col", { key = "tab_head", gap = "xs" }, tab_head_children)

	parts[#parts + 1] = ui.node("row", {
		key = "toolbar",
		justify = "between",
		align = "center",
		gap = "xs",
		wrap = true,
	}, {
		ui.node("tabs", {
			key = "filter_tabs",
			variant = "segmented",
			active = state.filter,
			items = {
				{ id = "all", label = "全部" },
				{ id = "pending", label = "待办" },
				{ id = "done", label = "已完成" },
			},
		}),
		ui.node("row", { key = "sort_controls", gap = "xs", align = "center", wrap = true }, {
			ui.node("tabs", {
				key = "tab_sort_tabs",
				variant = "segmented",
				active = state.tab_sort,
				items = {
					{ id = "manual", label = "默认" },
					{ id = "created_desc", label = "最新" },
					{ id = "created_asc", label = "最早" },
				},
			}),
			build_pin_pending_btn(state),
		}),
	})
	if total > 0 then
		parts[#parts + 1] = with(
			ui.meter(done / total, {
				ui.span(string.format("进度 %d / %d", done, total), "muted"),
			}),
			{ key = "progress" }
		)
	end

	if total == 0 then
		local empty_actions: { Node } = {
			ui.button("添加第一条待办", {
				key = "add_first",
				icon = "plus",
				variant = "primary",
				size = "sm",
				keys = { "a" },
				actions = { click = "focus_composer" },
			}),
		}
		if state.last_archived then
			empty_actions[#empty_actions + 1] = ui.button("撤销刚才归档", {
				key = "undo_btn",
				icon = "undo",
				variant = "quiet",
				size = "sm",
				keys = { "u" },
				actions = { click = "undo_archive" },
			})
		end
		parts[#parts + 1] = ui.node("empty", {
			key = "empty_tab",
			variant = "center",
			icon = "list-checks",
			title = "本标签页还没有 TODO",
			text = "每个标签页拥有独立的待办列表；输入框支持 Shift+Enter 换行写 Markdown 详情，Alt+V 贴图",
			grow = 1,
		}, empty_actions)
		return parts
	end

	local rows: { Node } = {}
	local tab_id = if cur_meta then cur_meta.tab_id else store.parse_tab_id(state.tab_key)
	local is_open = if cur_meta then cur_meta.open else true
	local ordered = store.sort_items(items, state.tab_sort, state.pin_pending)
	local show_time = state.tab_sort ~= "manual"
	local allow_reorder = state.tab_sort == "manual"
	for _, item in ordered do
		if item_matches_filter(item, state.filter) then
			rows[#rows + 1] = build_item_row(state, state.tab_key, item, tab_id, is_open, {
				show_time = show_time,
				allow_reorder = allow_reorder,
			})
		end
	end

	if #rows == 0 then
		parts[#parts + 1] = ui.node("empty", {
			key = "empty_filter",
			variant = "inline",
			frame = true,
			icon = "check",
			title = if state.filter == "pending" then "本标签页待办已全部完成" else "暂无已完成项目",
			text = "可切换到「全部」查看完整列表",
		}, {
			ui.button("显示全部", {
				key = "show_all",
				variant = "quiet",
				size = "sm",
				actions = { click = "filter_reset" },
			}),
		})
	else
		parts[#parts + 1] = ui.node("card", { key = "list_card", role = "todo-card" }, {
			ui.node("col", { key = "items", gap = "xs", transition = "layout" }, rows),
		})
	end

	local foot_btns: { Node } = {}
	if state.last_archived then
		foot_btns[#foot_btns + 1] = ui.button("撤销归档", {
			key = "undo_btn",
			icon = "undo",
			variant = "quiet",
			size = "sm",
			keys = { "u" },
			actions = { click = "undo_archive" },
		})
	end
	if done > 0 then
		foot_btns[#foot_btns + 1] = ui.button(string.format("归档已完成 (%d)", done), {
			key = "archive_done",
			icon = "inbox",
			variant = "quiet",
			size = "sm",
			keys = { "c" },
			actions = { click = "archive_tab_done" },
		})
	end
	if #foot_btns > 0 then
		parts[#parts + 1] = ui.node("row", {
			key = "foot_actions",
			justify = "end",
			gap = "xs",
		}, foot_btns)
	end

	return parts
end

local function build_group_card(state: PanelState, grp: TabSummary): Node?
	local rows: { Node } = {}
	local tab_id = if grp.meta then grp.meta.tab_id else store.parse_tab_id(grp.key)
	local ordered = store.sort_items(grp.items, "manual", state.pin_pending)
	for _, item in ordered do
		if item_matches_filter(item, state.filter) then
			rows[#rows + 1] = build_item_row(state, grp.key, item, tab_id, grp.open)
		end
	end
	if #rows == 0 and state.filter ~= "all" then
		return nil
	end

	local title_badges: { Node } = {
		ui.node("icon", {
			name = if grp.open then "tabs-h" else "clock",
			tone = if grp.is_current then "accent" elseif not grp.open then "warning" else "muted",
			shrink = 0,
		}),
		with(ui.text({ ui.span(grp.label, "strong") }), { role = "todo-truncate" }),
	}
	if grp.is_current then
		title_badges[#title_badges + 1] = with(ui.badge("当前页", "accent"), { shrink = 0 })
	elseif not grp.open then
		title_badges[#title_badges + 1] = with(ui.badge("已关闭", "warning"), { shrink = 0 })
	end
	title_badges[#title_badges + 1] = with(
		ui.text({
			ui.span(string.format("%d/%d", grp.done, grp.total), "muted num"),
		}),
		{ shrink = 0 }
	)

	local head_actions: { Node } = {
		ui.button("", {
			key = "add_here",
			icon = "plus",
			variant = if state.composer_tab_key == grp.key then "primary" else "quiet",
			size = "sm",
			title = "向此标签页添加待办",
			actions = { click = "target_tab=" .. grp.key },
		}),
	}
	if grp.open and not grp.is_current and tab_id then
		head_actions[#head_actions + 1] = ui.button("跳转", {
			key = "jump_btn",
			icon = "open",
			variant = "quiet",
			size = "sm",
			title = "切换到此标签页",
			actions = { click = "jump=" .. tostring(tab_id) },
		})
	elseif not grp.open then
		head_actions[#head_actions + 1] = ui.button("移入当前页", {
			key = "adopt_btn",
			icon = "forward",
			variant = "quiet",
			size = "sm",
			title = "将该已关闭标签页的待办合并到当前标签页",
			actions = { click = "adopt_tab=" .. grp.key },
		})
		head_actions[#head_actions + 1] = ui.button("", {
			key = "arch_tab_btn",
			icon = "inbox",
			variant = "quiet",
			size = "sm",
			title = "归档该已关闭标签页的全部待办",
			actions = { click = "archive_tab_group=" .. grp.key },
		})
	end

	local body_children: { Node } = {
		ui.node("row", {
			key = "grp_head",
			justify = "between",
			align = "center",
			gap = "sm",
			role = "todo-group-head",
		}, {
			ui.node("row", { key = "grp_title", gap = "xs", align = "center", grow = 1 }, title_badges),
			ui.node("row", { key = "grp_btns", gap = "xs", align = "center", basis = "content" }, head_actions),
		}),
	}

	if grp.subtitle then
		body_children[#body_children + 1] = ui.text({ ui.span(grp.subtitle, "muted mono") })
	end

	if #rows > 0 then
		body_children[#body_children + 1] = ui.node("col", { key = "grp_items", gap = "xs", transition = "layout" }, rows)
	else
		body_children[#body_children + 1] = ui.text({ ui.span("暂无待办事项", "muted") })
	end

	return ui.node("card", {
		key = "grp_" .. grp.key,
		tone = if grp.is_current then "accent" elseif not grp.open then "warning" else nil,
		role = "todo-card",
	}, body_children)
end

local function render_all_view(state: PanelState, overview: store.OverviewStats): { Node }
	local parts: { Node } = {}

	parts[#parts + 1] = ui.node("row", {
		key = "all_toolbar",
		justify = "between",
		align = "center",
		gap = "sm",
		wrap = true,
	}, {
		ui.text({
			ui.span(string.format("%d 个标签页", overview.tabs_with_todos), "strong"),
			ui.span(string.format(" · %d 待办 · %d 已完成", overview.pending, overview.done), "muted"),
		}),
		ui.node("row", { key = "all_controls", gap = "xs", align = "center", wrap = true }, {
			ui.node("tabs", {
				key = "sort_tabs",
				variant = "segmented",
				active = state.all_sort,
				items = {
					{ id = "grouped", label = "按标签页" },
					{ id = "created_desc", label = "最新添加" },
					{ id = "created_asc", label = "最早添加" },
				},
			}),
			build_pin_pending_btn(state),
			ui.node("tabs", {
				key = "filter_tabs",
				variant = "segmented",
				active = state.filter,
				items = {
					{ id = "all", label = "全部" },
					{ id = "pending", label = "待办" },
					{ id = "done", label = "已完成" },
				},
			}),
		}),
	})

	if overview.total > 0 then
		parts[#parts + 1] = with(
			ui.meter(overview.done / overview.total, {
				ui.span(string.format("总进度 %d / %d", overview.done, overview.total), "muted"),
			}),
			{ key = "all_progress" }
		)
	end

	if overview.total == 0 then
		local empty_btns: { Node } = {
			ui.button("在当前标签页新建待办", {
				key = "add_cur",
				icon = "plus",
				variant = "primary",
				size = "sm",
				keys = { "a" },
				actions = { click = "focus_composer" },
			}),
		}
		if state.last_archived then
			empty_btns[#empty_btns + 1] = ui.button("撤销归档", {
				key = "undo_btn",
				icon = "undo",
				variant = "quiet",
				size = "sm",
				keys = { "u" },
				actions = { click = "undo_archive" },
			})
		end
		parts[#parts + 1] = ui.node("empty", {
			key = "empty_all",
			variant = "center",
			icon = "layers",
			title = "所有标签页均无 TODO",
			text = "在任意标签页添加的待办都会汇总显示在这里",
			grow = 1,
		}, empty_btns)
		return parts
	end

	if state.all_sort == "grouped" then
		local group_cards: { Node } = {}
		for _, grp in overview.groups do
			if grp.total > 0 then
				local card = build_group_card(state, grp)
				if card then
					group_cards[#group_cards + 1] = card
				end
			end
		end

		if #group_cards == 0 then
			parts[#parts + 1] = ui.node("empty", {
				key = "empty_all_filtered",
				variant = "inline",
				frame = true,
				icon = "check",
				title = if state.filter == "pending" then "所有标签页的待办均已完成！" else "暂无已完成项目",
				text = "切换筛选条件可查看全部记录",
			}, {
				ui.button("显示全部", {
					key = "show_all",
					variant = "quiet",
					size = "sm",
					actions = { click = "filter_reset" },
				}),
			})
		else
			parts[#parts + 1] = ui.node("col", { key = "groups_list", gap = "sm" }, group_cards)
		end
	else
		local order: "asc" | "desc" = if state.all_sort == "created_asc" then "asc" else "desc"
		local flat = store.flat_items_by_created(overview, order, state.pin_pending)
		local rows: { Node } = {}
		for _, entry in flat do
			if item_matches_filter(entry.item, state.filter) then
				rows[#rows + 1] = build_item_row(state, entry.tab_key, entry.item, entry.tab_id, entry.tab_open, {
					show_tab_chip = true,
					tab_label = entry.tab_label,
					show_time = true,
					allow_reorder = false,
				})
			end
		end

		if #rows == 0 then
			parts[#parts + 1] = ui.node("empty", {
				key = "empty_flat_filtered",
				variant = "inline",
				frame = true,
				icon = "check",
				title = if state.filter == "pending" then "所有标签页的待办均已完成！" else "暂无已完成项目",
				text = "切换筛选条件可查看全部记录",
			}, {
				ui.button("显示全部", {
					key = "show_all",
					variant = "quiet",
					size = "sm",
					actions = { click = "filter_reset" },
				}),
			})
		else
			parts[#parts + 1] = ui.node("card", { key = "flat_card", role = "todo-card" }, {
				ui.node("col", { key = "flat_items", gap = "xs", transition = "layout" }, rows),
			})
		end
	end

	local foot_btns: { Node } = {}
	if state.last_archived then
		foot_btns[#foot_btns + 1] = ui.button("撤销归档", {
			key = "undo_btn",
			icon = "undo",
			variant = "quiet",
			size = "sm",
			keys = { "u" },
			actions = { click = "undo_archive" },
		})
	end
	if overview.done > 0 then
		foot_btns[#foot_btns + 1] = ui.button(string.format("归档全部已完成 (%d)", overview.done), {
			key = "archive_all_done",
			icon = "inbox",
			variant = "quiet",
			size = "sm",
			keys = { "c" },
			actions = { click = "archive_all_done" },
		})
	end
	if #foot_btns > 0 then
		parts[#parts + 1] = ui.node("row", {
			key = "all_foot",
			justify = "end",
			gap = "xs",
		}, foot_btns)
	end

	return parts
end

local function build_archived_row(state: PanelState, arch: ArchivedItem): Node
	local ref = make_archive_ref(arch.id)
	local is_selected = state.selected_ref == ref
	local row_role = "todo-item todo-item--archived"
	if is_selected then
		row_role ..= " todo-item--selected"
	end
	if arch.done then
		row_role ..= " todo-item--done"
	end

	local menu_items: { any } = {
		{
			id = "open_arch_detail=" .. arch.id,
			label = "查看详情",
			icon = "eye",
			keys = "enter",
		},
		{
			id = "restore_arch=" .. arch.id,
			label = "恢复待办",
			icon = "undo",
			keys = "r",
		},
		{
			id = "copy_arch_text=" .. arch.id,
			label = "复制内容 (Markdown)",
			icon = "copy",
		},
		"-",
		{
			id = "ask_purge_one=" .. arch.id,
			label = "彻底删除",
			icon = "trash",
			danger = true,
		},
	}

	local meta_nodes: { Node } = {
		ui.badge(arch.origin_tab_label, "muted"),
	}
	if arch.detail and arch.detail ~= "" then
		meta_nodes[#meta_nodes + 1] = ui.node("row", { key = "has_detail", gap = "xs", align = "center", role = "todo-meta-pill" }, {
			ui.node("icon", { name = "note", tone = "muted" }),
			ui.text({ ui.span("详情", "muted") }),
		})
	end
	if #arch.images > 0 then
		meta_nodes[#meta_nodes + 1] = ui.node("row", { key = "has_imgs", gap = "xs", align = "center", role = "todo-meta-pill" }, {
			ui.node("icon", { name = "image", tone = "muted" }),
			ui.text({ ui.span(tostring(#arch.images), "muted num") }),
		})
	end
	if arch.archived_at > 0 then
		meta_nodes[#meta_nodes + 1] = ui.text({ ui.span("归档于 " .. format_time(arch.archived_at), "muted num") })
	end

	local arch_extra = "来自 " .. arch.origin_tab_label
	if arch.archived_at > 0 then
		arch_extra ..= " · 归档于 " .. format_time(arch.archived_at)
	end
	local arch_hc = build_item_hovercard(
		arch.title,
		arch.detail,
		#arch.images,
		arch.done,
		arch.priority,
		arch.created_at,
		arch_extra
	)

	local text_box = ui.node("col", {
		key = "label",
		grow = 1,
		gap = "xs",
		role = "todo-item-label",
		title = "单击选中 · 双击或按 Enter 查看归档详情",
		hovercard = arch_hc,
		actions = {
			click = "select=" .. ref,
			dblclick = "open_arch_detail=" .. arch.id,
			menu = menu_items,
		},
	}, {
		ui.text({ ui.span(arch.title, if arch.done then "muted" else nil) }),
		ui.node("row", { key = "meta_row", gap = "xs", align = "center", wrap = true, role = "todo-item-meta" }, meta_nodes),
	})

	return ui.node("row", {
		key = "arch_" .. arch.id,
		gap = "sm",
		align = "center",
		role = row_role,
		actions = { menu = menu_items },
	}, {
		ui.node("icon", {
			name = if arch.done then "check" else "inbox",
			tone = if arch.done then "success" else "muted",
			shrink = 0,
		}),
		text_box,
		ui.node("row", { key = "acts", gap = "xs", align = "center", basis = "content", role = "todo-row-acts" }, {
			ui.button("", {
				key = "view_btn",
				icon = "eye",
				variant = "quiet",
				size = "sm",
				role = "todo-row-act",
				title = "查看详情 (Enter)",
				actions = { click = "open_arch_detail=" .. arch.id },
			}),
			ui.button("恢复", {
				key = "restore_btn",
				icon = "undo",
				variant = "quiet",
				size = "sm",
				role = "todo-row-act",
				title = "恢复待办 (r)",
				actions = { click = "restore_arch=" .. arch.id },
			}),
			ui.button("", {
				key = "purge_btn",
				icon = "trash",
				variant = "quiet",
				size = "sm",
				role = "todo-row-act",
				title = "彻底删除 (D)",
				actions = { click = "ask_purge_one=" .. arch.id },
			}),
		}),
	})
end

local function render_archive_view(state: PanelState, archived: { ArchivedItem }): { Node }
	local parts: { Node } = {}
	local count = #archived

	local right_btns: { Node } = {}
	if count > 0 then
		right_btns[#right_btns + 1] = ui.button(string.format("清空归档 (%d)", count), {
			key = "purge_all_btn",
			icon = "trash",
			variant = "danger",
			size = "sm",
			actions = { click = "ask_purge_all" },
		})
	end

	parts[#parts + 1] = ui.node("row", {
		key = "arch_toolbar",
		justify = "between",
		align = "center",
		gap = "sm",
		wrap = true,
	}, {
		ui.node("row", { key = "arch_head", gap = "xs", align = "center" }, {
			ui.node("icon", { name = "inbox", tone = "muted" }),
			ui.text({
				ui.span("已归档 TODO ", "strong"),
				ui.span(string.format("(%d 条 · 逻辑删除，可随时恢复)", count), "muted"),
			}),
		}),
		ui.node("row", { key = "arch_actions", gap = "xs", align = "center" }, right_btns),
	})

	if count == 0 then
		parts[#parts + 1] = ui.node("empty", {
			key = "empty_arch",
			variant = "center",
			icon = "inbox",
			title = "归档箱为空",
			text = "逻辑删除的待办或「归档已完成」会保留在这里，不会丢失详情与图片",
			grow = 1,
		})
		return parts
	end

	local rows: { Node } = {}
	for _, arch in archived do
		rows[#rows + 1] = build_archived_row(state, arch)
	end

	parts[#parts + 1] = ui.node("card", { key = "arch_card", role = "todo-card" }, {
		ui.node("col", { key = "arch_items", gap = "xs" }, rows),
	})

	return parts
end

-- Builds a gallery where all `image` nodes are direct siblings so Tern's native lightbox
-- automatically supports click-to-zoom AND multi-image stepping across all images in the TODO.
local function build_image_gallery(
	state: PanelState,
	images: { TodoImage },
	allow_remove: boolean,
	remove_act_prefix: string
): Node
	local img_nodes: { Node } = {}
	for i, img in images do
		local blob_id = ensure_blob(state, img)
		local display_name = img.name or string.format("图片 %d (%s)", i, string.upper(img.ext))
		local host_path = store.image_path(img)

		local img_menu: { any } = {
			{
				id = "copy_img=" .. img.hash,
				label = "复制图片到剪贴板",
				icon = "copy",
			},
		}
		if allow_remove then
			img_menu[#img_menu + 1] = "-"
			img_menu[#img_menu + 1] = {
				id = remove_act_prefix .. "=" .. img.hash,
				label = "移除图片",
				icon = "trash",
				danger = true,
			}
		end

		local over_btns: { Node } = {
			ui.button("", {
				key = "cp",
				icon = "copy",
				variant = "quiet",
				size = "sm",
				role = "todo-img-btn",
				title = "复制图片到剪贴板",
				actions = { click = "copy_img=" .. img.hash },
			}),
		}
		if allow_remove then
			over_btns[#over_btns + 1] = ui.button("", {
				key = "rm",
				icon = "trash",
				variant = "quiet",
				size = "sm",
				role = "todo-img-btn",
				title = "移除图片",
				actions = { click = remove_act_prefix .. "=" .. img.hash },
			})
		end

		local overlay_bar = ui.node("row", {
			key = "bar",
			justify = "end",
			align = "center",
			gap = "xs",
			role = "todo-img-overbar",
		}, over_btns)

		-- Important: NO `click` in `actions` so clicking the image body triggers Tern's native zoom lightbox.
		img_nodes[#img_nodes + 1] = ui.node("image", {
			key = "img_" .. img.hash,
			blob = blob_id,
			alt = display_name,
			title = string.format("%s · %s · 点击放大查看", display_name, format_bytes(img.bytes)),
			path = host_path,
			max = { h = "10lines" },
			role = "todo-detail-img",
			actions = { menu = img_menu },
		}, {
			overlay_bar,
		})
	end

	return ui.node("row", {
		key = "img_gallery",
		wrap = true,
		gap = "sm",
		align = "start",
		role = "todo-img-gallery",
	}, img_nodes)
end

local function build_detail_overlay(state: PanelState): Node?
	local d = state.detail
	if not d then
		return nil
	end

	local item: TodoItem?
	local archived: ArchivedItem? = nil
	local tab_label = ""
	local tab_id: number? = nil
	local tab_open = false

	if d.source == "active" then
		item = store.get_item(d.tab_key, d.item_id)
		local meta = store.get_tab_meta(d.tab_key)
		tab_label = store.tab_label(meta, d.tab_key)
		tab_id = if meta then meta.tab_id else store.parse_tab_id(d.tab_key)
		tab_open = if meta then meta.open else true
	else
		archived = store.get_archived_item(d.item_id)
		if archived then
			item = archived :: any
			tab_label = archived.origin_tab_label
		end
	end

	if not item then
		state.detail = nil
		return nil
	end

	local ref = make_ref(d.tab_key, item.id)
	local end_bar = ui.node("row", { key = "end_bar", gap = "xs", align = "center" }, {
		ui.button("", {
			key = "close_btn",
			icon = "x",
			variant = "quiet",
			size = "sm",
			title = "关闭 (Esc)",
			actions = { click = "close_detail" },
		}),
	})

	local body_children: { Node } = {}
	local foot_bar: Node

	if d.editing and d.source == "active" then
		body_children[#body_children + 1] = ui.text({ ui.span("标题", "strong") })
		body_children[#body_children + 1] = ui.node("editor", {
			key = "edit_title",
			variant = "field",
			text = d.title_buf.text,
			cursor = d.title_buf.cursor,
			anchor = d.title_buf.anchor,
			maxLines = 3,
			placeholder = "输入待办标题（自动换行显示）…",
			aria = "待办标题",
		})

		body_children[#body_children + 1] = ui.node("row", {
			key = "detail_label_row",
			justify = "between",
			align = "center",
		}, {
			ui.text({ ui.span("详情（支持 Markdown）", "strong") }),
			ui.text({ ui.span("Enter 换行 · Ctrl/Cmd+Enter 保存 · Tab 切换输入框", "muted") }),
		})
		body_children[#body_children + 1] = ui.node("editor", {
			key = "edit_detail",
			variant = "field",
			text = d.detail_buf.text,
			cursor = d.detail_buf.cursor,
			anchor = d.detail_buf.anchor,
			maxLines = 12,
			placeholder = "输入 Markdown 详细说明、代码片段、步骤清单…",
			aria = "待办详情",
		})

		body_children[#body_children + 1] = ui.node("row", {
			key = "edit_img_head",
			justify = "between",
			align = "center",
		}, {
			ui.text({
				ui.span("图片附件 ", "strong"),
				ui.span(string.format("(%d)", #d.edit_images), "muted num"),
			}),
			ui.button("粘贴图片", {
				key = "paste_edit_img",
				icon = "image",
				variant = "quiet",
				size = "sm",
				keys = { "alt", "v" },
				actions = { click = "paste_img_detail_edit" },
			}),
		})

		if #d.edit_images > 0 then
			body_children[#body_children + 1] = build_image_gallery(state, d.edit_images, true, "remove_edit_img")
		else
			body_children[#body_children + 1] = ui.text({
				ui.span("按 Alt+V 或点击「粘贴图片」从系统剪贴板添加截图", "muted"),
			})
		end

		foot_bar = ui.node("row", { key = "foot_bar", justify = "end", gap = "xs", align = "center" }, {
			ui.button("取消", {
				key = "cancel_btn",
				variant = "quiet",
				size = "sm",
				keys = { "esc" },
				actions = { click = "cancel_detail_edit" },
			}),
			ui.button("保存", {
				key = "save_btn",
				icon = "save",
				variant = "primary",
				size = "sm",
				keys = { "ctrl", "enter" },
				actions = { click = "save_detail_edit" },
			}),
		})
	else
		-- View mode
		local header_left: { Node } = {}
		if d.source == "active" then
			header_left[#header_left + 1] = ui.el("input", {
				key = "detail_chk",
				class = "todo-checkbox",
				type = "checkbox",
				name = "detail_chk_" .. ref,
				value = ref,
				checked = item.done,
				title = if item.done then "标记为未完成 (Space)" else "标记为已完成 (Space)",
			})
		else
			header_left[#header_left + 1] = ui.badge("已归档", "warning")
		end
		header_left[#header_left + 1] = with(
			ui.text({ ui.span(item.title, if item.done then "muted strong" else "strong") }),
			{ grow = 1, role = "todo-detail-title" }
		)

		local header_right: { Node } = {}
		if d.source == "active" then
			local prio_label = if item.priority == "high"
				then "紧急"
				elseif item.priority == "low" then "低"
				else "普通"
			local prio_tone = if item.priority == "high"
				then "error"
				elseif item.priority == "low" then "muted"
				else "neutral"
			header_right[#header_right + 1] = with(ui.badge(prio_label, prio_tone), {
				key = "detail_prio",
				title = "点击切换优先级 (p)",
				actions = { click = "prio=" .. ref },
			})
			if tab_open and tab_id and d.tab_key ~= state.tab_key then
				header_right[#header_right + 1] = ui.button("跳转标签页", {
					key = "detail_jump",
					icon = "open",
					variant = "quiet",
					size = "sm",
					actions = { click = "jump=" .. tostring(tab_id) },
				})
			end
		end

		body_children[#body_children + 1] = ui.node("row", {
			key = "title_section",
			justify = "between",
			align = "center",
			gap = "sm",
		}, {
			ui.node("row", { key = "title_left", gap = "sm", align = "center", grow = 1 }, header_left),
			ui.node("row", { key = "title_right", gap = "xs", align = "center", basis = "content" }, header_right),
		})

		-- Markdown detail body
		if item.detail and item.detail ~= "" then
			body_children[#body_children + 1] = ui.node("card", {
				key = "detail_md_card",
				role = "todo-detail-md",
			}, {
				ui.md(item.detail),
			})
		elseif d.source == "active" then
			body_children[#body_children + 1] = ui.node("card", {
				key = "detail_md_empty",
				role = "todo-detail-md-empty",
			}, {
				ui.text({ ui.span("暂无详细说明，按 e 编辑 Markdown 详情，或按 Alt+V 粘贴图片", "muted") }),
			})
		end

		-- Structured image gallery (native click-to-zoom lightbox + per-image Copy/Remove)
		if #item.images > 0 or d.source == "active" then
			local img_head_right: { Node } = {}
			if #item.images > 0 then
				img_head_right[#img_head_right + 1] = ui.text({ ui.span("点击图片放大缩放", "muted") })
			end
			if d.source == "active" then
				img_head_right[#img_head_right + 1] = ui.button("粘贴图片", {
					key = "paste_view_img",
					icon = "image",
					variant = "quiet",
					size = "sm",
					keys = { "alt", "v" },
					actions = { click = "paste_img_detail_view" },
				})
			end

			body_children[#body_children + 1] = ui.node("row", {
				key = "img_head",
				justify = "between",
				align = "center",
				gap = "sm",
			}, {
				ui.node("row", { key = "img_title", gap = "xs", align = "center" }, {
					ui.node("icon", { name = "image", tone = if #item.images > 0 then "accent" else "muted" }),
					ui.text({
						ui.span("图片附件 ", "strong"),
						ui.span(string.format("(%d)", #item.images), "muted num"),
					}),
				}),
				ui.node("row", { key = "img_head_r", gap = "xs", align = "center" }, img_head_right),
			})

			if #item.images > 0 then
				body_children[#body_children + 1] =
					build_image_gallery(state, item.images, d.source == "active", "remove_detail_img")
			end
		end

		-- Timestamps metadata
		local ts_parts: { string } = {
			"创建：" .. format_full_time(item.created_at),
		}
		if item.updated_at > item.created_at then
			ts_parts[#ts_parts + 1] = "更新：" .. format_full_time(item.updated_at)
		end
		if item.done and item.done_at then
			ts_parts[#ts_parts + 1] = "完成：" .. format_full_time(item.done_at)
		end
		if archived and archived.archived_at > 0 then
			ts_parts[#ts_parts + 1] = "归档：" .. format_full_time(archived.archived_at)
		end
		body_children[#body_children + 1] = ui.text({ ui.span(table.concat(ts_parts, " · "), "muted num") })

		if d.source == "active" then
			foot_bar = ui.node("row", { key = "foot_bar", justify = "between", gap = "xs", align = "center", wrap = true }, {
				ui.button("归档", {
					key = "arch_btn",
					icon = "inbox",
					variant = "danger",
					size = "sm",
					keys = { "d" },
					actions = { click = "archive=" .. ref },
				}),
				ui.node("row", { key = "foot_right", gap = "xs", align = "center" }, {
					ui.button("复制文本", {
						key = "copy_md_btn",
						icon = "copy",
						variant = "quiet",
						size = "sm",
						actions = { click = "copy_text=" .. ref },
					}),
					ui.button("编辑", {
						key = "edit_btn",
						icon = "pen",
						variant = "primary",
						size = "sm",
						keys = { "e" },
						actions = { click = "enter_detail_edit" },
					}),
				}),
			})
		else
			foot_bar = ui.node("row", { key = "foot_bar", justify = "between", gap = "xs", align = "center", wrap = true }, {
				ui.button("彻底删除", {
					key = "purge_btn",
					icon = "trash",
					variant = "danger",
					size = "sm",
					actions = { click = "ask_purge_one=" .. item.id },
				}),
				ui.node("row", { key = "foot_right", gap = "xs", align = "center" }, {
					ui.button("复制文本", {
						key = "copy_md_btn",
						icon = "copy",
						variant = "quiet",
						size = "sm",
						actions = { click = "copy_arch_text=" .. item.id },
					}),
					ui.button("恢复待办", {
						key = "restore_btn",
						icon = "undo",
						variant = "primary",
						size = "sm",
						keys = { "r" },
						actions = { click = "restore_arch=" .. item.id },
					}),
				}),
			})
		end
	end

	body_children[#body_children + 1] = end_bar
	body_children[#body_children + 1] = foot_bar

	local ov_props: { [string]: any } = {
		key = "detail",
		icon = if d.source == "archive" then "inbox" elseif d.editing then "pen" else "list-checks",
		head = { ui.span(if d.editing then "编辑待办" elseif d.source == "archive" then "已归档待办" else "待办详情") },
		meta = { ui.span(tab_label, "muted") },
		modal = true,
		["end"] = "layer.detail.end_bar",
		foot = "layer.detail.foot_bar",
		role = "todo-detail-overlay",
	}
	if state.cx.cols >= 95 then
		ov_props.side = "right"
		ov_props.variant = "inset"
		ov_props.size = "lg"
	else
		ov_props.size = "full"
	end

	return ui.node("overlay", ov_props, body_children)
end

local function build_confirm_overlay(state: PanelState): Node?
	local c = state.confirm
	if not c then
		return nil
	end
	return ui.node("overlay", {
		key = "confirm",
		icon = "trash",
		head = { ui.span(c.title) },
		size = "sm",
		modal = true,
		foot = "layer.confirm.foot_bar",
	}, {
		ui.text({ ui.span(c.message, "muted") }),
		ui.node("row", { key = "foot_bar", gap = "xs", justify = "end" }, {
			ui.button("取消", {
				key = "cancel",
				variant = "quiet",
				size = "sm",
				keys = { "esc" },
				actions = { click = "confirm_cancel" },
			}),
			ui.button("彻底删除", {
				key = "ok",
				icon = "trash",
				variant = "danger",
				size = "sm",
				keys = { "enter" },
				actions = { click = "confirm_ok" },
			}),
		}),
	})
end

local function build_dock(state: PanelState): Node
	if state.view_mode == "archive" then
		return ui.node("col", { gap = "xs", role = "todo-dock" }, {
			ui.text({
				ui.span("j/k 选择 · Enter 查看详情 · r 恢复 · D 彻底删除 · Tab 切换视图", "muted"),
			}),
		})
	end

	local dock_children: { Node } = {}

	if state.view_mode == "all" then
		local target_key = active_composer_target(state)
		local target_meta = store.get_tab_meta(target_key)
		local target_name = store.tab_label(target_meta, target_key)
		local row_items: { Node } = {
			ui.text({
				ui.span("添加至：", "muted"),
				ui.span(target_name, "strong"),
			}),
		}
		if state.composer_tab_key and state.composer_tab_key ~= state.tab_key then
			row_items[#row_items + 1] = ui.button("切回当前页", {
				key = "reset_target",
				variant = "quiet",
				size = "sm",
				actions = { click = "reset_target" },
			})
		end
		dock_children[#dock_children + 1] = ui.node("row", {
			key = "target_banner",
			justify = "between",
			align = "center",
		}, row_items)
	end

	-- Draft attached images tray above the composer
	if #state.draft_images > 0 then
		local att_nodes: { Node } = {}
		local use_pill = #state.draft_images > 4
		for i, img in state.draft_images do
			local blob_id = ensure_blob(state, img)
			att_nodes[#att_nodes + 1] = ui.node("attachment", {
				key = "dimg_" .. img.hash,
				variant = if use_pill then "pill" else "tile",
				name = img.name or string.format("image-%d.%s", i, img.ext),
				ext = img.ext,
				mime = img.mime,
				size = img.bytes,
				blob = blob_id,
				removable = true,
			})
		end
		dock_children[#dock_children + 1] = ui.node("row", {
			key = "draft_imgs",
			gap = "xs",
			wrap = true,
			role = "todo-draft-imgs",
		}, att_nodes)
	end

	-- Bold-decorate line 1 (title) while lines 2+ render normally (Markdown detail)
	local decor: { any } = {}
	local first_len = utf16.first_line_len(state.draft_buf.text)
	if first_len > 0 then
		decor[1] = { from = 0, to = first_len, s = "strong" }
	end

	-- Keep `composer` as a direct child of `dock` root (`id = "dock.composer"`).
	dock_children[#dock_children + 1] = ui.node("editor", {
		key = "composer",
		variant = "field",
		text = state.draft_buf.text,
		cursor = state.draft_buf.cursor,
		anchor = state.draft_buf.anchor,
		decor = decor,
		maxLines = 6,
		placeholder = "输入待办标题（Enter 添加 · Shift+Enter 换行写详情 · Alt+V 贴图）…",
		aria = "添加待办",
		buttons = {
			{
				act = "paste_img_composer",
				icon = "image",
				title = "从剪贴板粘贴图片 (Alt+V)",
			},
			{
				act = "submit",
				text = "添加",
				variant = "primary",
				keys = { "enter" },
			},
		},
	})

	local is_composer_focused = state.focus_id == "dock.composer"
	local legend = if is_composer_focused
		then "Enter 保存 · Shift+Enter 换行写详情 · Alt+V 贴图 · Esc 切回列表"
		elseif state.view_mode == "all"
		then "j/k 选择 · Enter 详情 · Space 完成 · e 编辑 · s 排序 · d 归档 · a 新建 · Tab 切换"
		else "j/k 选择 · Enter 详情 · Space 完成 · e 编辑 · p 优先级 · d 归档 · a 新建 · Tab 切换"
	dock_children[#dock_children + 1] = ui.text({
		ui.span(legend, "muted"),
	})

	return ui.node("col", { gap = "xs", role = "todo-dock" }, dock_children)
end

-- ============================================================================
-- Block Definition
-- ============================================================================

local function next_view_mode(cur: ViewMode): ViewMode
	if cur == "tab" then
		return "all"
	elseif cur == "all" then
		return "archive"
	end
	return "tab"
end

local function next_tab_sort_mode(cur: TabSortMode): TabSortMode
	if cur == "manual" then
		return "created_desc"
	elseif cur == "created_desc" then
		return "created_asc"
	end
	return "manual"
end

local function next_sort_mode(cur: AllSortMode): AllSortMode
	if cur == "grouped" then
		return "created_desc"
	elseif cur == "created_desc" then
		return "created_asc"
	end
	return "grouped"
end

local panel_def: BlockDef<PanelState> = {
	font = "sans",
	features = { "edit", "undo" },

	init = function(cx: BlockCx, args: { string }, saved: any): PanelState
		prune_panels()

		local saved_tbl = if type(saved) == "table" then saved else nil
		local initial_tab = if args[1] and args[1] ~= ""
			then args[1]
			elseif saved_tbl and type(saved_tbl.tab_key) == "string" and saved_tbl.tab_key ~= "" then saved_tbl.tab_key
			else "default"

		local raw_mode = if args[2] and args[2] ~= ""
			then args[2]
			elseif saved_tbl and type(saved_tbl.view_mode) == "string" then saved_tbl.view_mode
			elseif initial_tab == "default" then "all"
			else "tab"
		local mode: ViewMode = if raw_mode == "all" or raw_mode == "archive" then raw_mode else "tab"

		local raw_filter = if saved_tbl and type(saved_tbl.filter) == "string" then saved_tbl.filter else "all"
		local filter: FilterMode = if raw_filter == "pending" or raw_filter == "done" then raw_filter else "all"

		local raw_tab_sort = if saved_tbl and type(saved_tbl.tab_sort) == "string" then saved_tbl.tab_sort else "manual"
		local tab_sort: TabSortMode = if raw_tab_sort == "created_desc" or raw_tab_sort == "created_asc"
			then raw_tab_sort
			else "manual"

		local raw_sort = if saved_tbl and type(saved_tbl.all_sort) == "string" then saved_tbl.all_sort else "grouped"
		local all_sort: AllSortMode = if raw_sort == "created_desc" or raw_sort == "created_asc"
			then raw_sort
			else "grouped"

		local pin_pending = if saved_tbl and type(saved_tbl.pin_pending) == "boolean"
			then saved_tbl.pin_pending
			else true

		local state: PanelState = {
			cx = cx,
			started_ms = tern.now(),
			stopped = false,
			tab_key = initial_tab,
			composer_tab_key = nil,
			view_mode = mode,
			filter = filter,
			tab_sort = tab_sort,
			all_sort = all_sort,
			pin_pending = pin_pending,
			selected_ref = nil,
			focus_id = if mode == "tab" then "dock.composer" else nil,
			draft_buf = new_buf(""),
			draft_images = {},
			detail = nil,
			confirm = nil,
			last_archived = nil,
			sent_blobs = {},
		}
		open_panels[cx.pane] = state

		if state.focus_id then
			set_focus(state, state.focus_id, true)
		end

		return state
	end,

	title = function(state: PanelState): string
		if state.view_mode == "archive" then
			local n = #store.get_archive()
			return if n > 0 then string.format("已归档 TODO (%d)", n) else "已归档 TODO"
		end
		if state.view_mode == "all" then
			local ov = store.overview(state.tab_key, false)
			if ov.pending > 0 then
				return string.format("所有 TODO (%d)", ov.pending)
			end
			return "所有 TODO"
		end
		local total, pending = store.tab_counts(state.tab_key)
		if total > 0 then
			return string.format("TODO (%d/%d)", total - pending, total)
		end
		return "TODO"
	end,

	view = function(state: PanelState, _cx: BlockCx): BlockView
		local visible = collect_visible(state)
		ensure_selection(state, visible)

		local _, cur_pending = store.tab_counts(state.tab_key)
		local overview = store.overview(state.tab_key, false)
		local archived = store.get_archive()
		local arch_count = #archived

		local top_tabs = ui.node("tabs", {
			key = "mode_tabs",
			active = state.view_mode,
			items = {
				{
					id = "tab",
					label = {
						ui.span("当前标签页 "),
						ui.span(tostring(cur_pending), if cur_pending > 0 then "accent num" else "muted num"),
					},
				},
				{
					id = "all",
					label = {
						ui.span("所有 TODO "),
						ui.span(tostring(overview.pending), if overview.pending > 0 then "accent num" else "muted num"),
					},
				},
				{
					id = "archive",
					label = {
						ui.span("已归档 "),
						ui.span(tostring(arch_count), "muted num"),
					},
				},
			},
		})

		local children: { Node } = { top_tabs }
		local body_nodes = if state.view_mode == "tab"
			then render_tab_view(state, store.get_tab_meta(state.tab_key))
			elseif state.view_mode == "all" then render_all_view(state, overview)
			else render_archive_view(state, archived)
		for _, n in body_nodes do
			children[#children + 1] = n
		end

		local layer_children: { Node } = {}
		local detail_ov = build_detail_overlay(state)
		if detail_ov then
			layer_children[#layer_children + 1] = detail_ov
		end
		local confirm_ov = build_confirm_overlay(state)
		if confirm_ov then
			layer_children[#layer_children + 1] = confirm_ov
		end

		return {
			main = ui.node("col", { gap = "sm", role = "todo-main" }, children),
			dock = build_dock(state),
			layer = if #layer_children > 0 then ui.col(layer_children) else nil,
		}
	end,

	key = function(state: PanelState, k: Key, cx: BlockCx): boolean?
		-- 1. Confirm modal owns keys first
		if state.confirm then
			if k.name == "escape" then
				state.confirm = nil
				return true
			elseif k.name == "enter" then
				local c = state.confirm
				state.confirm = nil
				if c.kind == "purge_one" and c.item_id then
					if store.purge_archived(c.item_id, protected_draft_hashes()) then
						if state.detail and state.detail.source == "archive" and state.detail.item_id == c.item_id then
							close_detail(state)
						end
						notify_other_panels(cx.pane)
						cx:toast("info", "已彻底删除待办")
					end
				elseif c.kind == "purge_all" then
					local n = store.purge_all_archived(protected_draft_hashes())
					if state.detail and state.detail.source == "archive" then
						close_detail(state)
					end
					if n > 0 then
						notify_other_panels(cx.pane)
						cx:toast("info", string.format("已彻底清空 %d 条归档待办", n))
					end
				end
				return true
			end
			return false
		end

		-- 2. Detail overlay owns keys while open
		if state.detail then
			local d = state.detail
			if d.editing and d.source == "active" then
				if k.name == "escape" then
					cancel_detail_edit(state)
					return true
				elseif k.name == "enter" and (k.ctrl or k.meta) then
					save_detail_edit(state)
					return true
				elseif is_paste_image_key(k) then
					start_paste_image(state, "detail_edit", d.tab_key, d.item_id, nil)
					return true
				elseif k.name == "tab" and not k.ctrl and not k.alt and not k.meta then
					if d.active_field == "title" then
						d.active_field = "detail"
						set_focus(state, "layer.detail.edit_detail")
					else
						d.active_field = "title"
						set_focus(state, "layer.detail.edit_title")
					end
					return true
				elseif d.active_field == "title" then
					if k.name == "enter" then
						-- Enter in title jumps to detail body smoothly
						d.active_field = "detail"
						set_focus(state, "layer.detail.edit_detail")
						return true
					end
					return buf_handle_key(d.title_buf, k, true)
				else
					-- Multi-line detail editor: Enter inserts newline
					if k.name == "enter" then
						local lo, hi = buf_selection(d.detail_buf)
						buf_splice(d.detail_buf, lo or d.detail_buf.cursor, hi or d.detail_buf.cursor, "\n", false)
						return true
					end
					return buf_handle_key(d.detail_buf, k, false)
				end
			else
				-- Detail view mode
				if k.name == "escape" or k.name == "q" then
					close_detail(state)
					return true
				elseif d.source == "active" then
					if k.name == "e" and not k.ctrl and not k.alt and not k.meta then
						enter_detail_edit(state)
						return true
					elseif k.name == "space" then
						store.toggle_item(d.tab_key, d.item_id)
						notify_other_panels(cx.pane)
						cx:open("todo://chrome")
						return true
					elseif k.name == "p" then
						store.cycle_priority(d.tab_key, d.item_id)
						notify_other_panels(cx.pane)
						return true
					elseif is_paste_image_key(k) then
						start_paste_image(state, "detail_view", d.tab_key, d.item_id, nil)
						return true
					elseif k.name == "d" and not k.ctrl and not k.alt and not k.meta then
						archive_by_ref(state, make_ref(d.tab_key, d.item_id))
						return true
					end
				elseif d.source == "archive" then
					if k.name == "r" and not k.ctrl and not k.alt and not k.meta then
						restore_archived_by_id(state, d.item_id)
						return true
					end
				end
				return false
			end
		end

		-- 3. Bottom composer focused mode
		if state.focus_id == "dock.composer" and state.view_mode ~= "archive" then
			if k.name == "escape" then
				set_focus(state, nil)
				return true
			elseif k.name == "tab" and not k.ctrl and not k.alt and not k.meta and state.draft_buf.text == "" and #state.draft_images == 0 then
				state.view_mode = next_view_mode(state.view_mode)
				state.composer_tab_key = nil
				if state.view_mode == "archive" then
					set_focus(state, nil)
				end
				return true
			elseif is_paste_image_key(k) then
				start_paste_image(state, "composer", nil, nil, nil)
				return true
			elseif k.name == "enter" then
				if k.shift or k.alt then
					-- Shift+Enter / Alt+Enter inserts a soft newline for Markdown detail
					local lo, hi = buf_selection(state.draft_buf)
					buf_splice(state.draft_buf, lo or state.draft_buf.cursor, hi or state.draft_buf.cursor, "\n", false)
					return true
				elseif not k.ctrl and not k.meta then
					submit_composer(state)
					return true
				end
			elseif (k.name == "down" or k.name == "up") and state.draft_buf.text == "" and #state.draft_images == 0 then
				set_focus(state, nil)
				move_selection(state, if k.name == "down" then 1 else -1)
				return true
			elseif k.name == "backspace" and state.draft_buf.text == "" and #state.draft_images > 0 then
				local removed = table.remove(state.draft_images)
				if removed then
					store.gc_images({ removed }, protected_draft_hashes())
				end
				return true
			else
				return buf_handle_key(state.draft_buf, k, false)
			end
		end

		-- 4. List navigation mode
		if k.name == "tab" and not k.ctrl and not k.alt and not k.meta then
			state.view_mode = next_view_mode(state.view_mode)
			state.composer_tab_key = nil
			return true
		elseif k.name == "j" or k.name == "down" then
			move_selection(state, 1)
			return true
		elseif k.name == "k" or k.name == "up" then
			move_selection(state, -1)
			return true
		elseif k.name == "enter" then
			local sel = ensure_selection(state, collect_visible(state))
			if sel then
				if sel.source == "active" then
					open_detail_active(state, sel.tab_key, sel.item, false)
				elseif sel.archived then
					open_detail_archive(state, sel.archived)
				end
				return true
			end
			return false
		elseif state.view_mode == "archive" then
			if k.name == "r" then
				local sel = ensure_selection(state, collect_visible(state))
				if sel and sel.archived then
					restore_archived_by_id(state, sel.archived.id)
					return true
				end
				return false
			elseif k.shift and k.name == "d" then
				local sel = ensure_selection(state, collect_visible(state))
				if sel and sel.archived then
					state.confirm = {
						kind = "purge_one",
						item_id = sel.archived.id,
						title = "彻底删除已归档待办？",
						message = string.format("「%s」及其独享图片附件将被永久删除，无法恢复。", sel.archived.title),
					}
					return true
				end
				return false
			elseif k.name == "q" or k.name == "escape" then
				state.stopped = true
				open_panels[cx.pane] = nil
				cx:exit(0)
				return false
			end
			return false
		end

		-- Active list shortcuts ("tab" & "all" modes)
		if k.name == "1" then
			state.filter = "all"
			return true
		elseif k.name == "2" then
			state.filter = "pending"
			return true
		elseif k.name == "3" then
			state.filter = "done"
			return true
		elseif k.name == "s" and not k.ctrl and not k.alt and not k.meta then
			if state.view_mode == "tab" then
				state.tab_sort = next_tab_sort_mode(state.tab_sort)
				return true
			elseif state.view_mode == "all" then
				state.all_sort = next_sort_mode(state.all_sort)
				return true
			end
			return false
		elseif k.name == "t" and not k.ctrl and not k.alt and not k.meta then
			state.pin_pending = not state.pin_pending
			return true
		elseif k.name == "a" or k.name == "i" or k.name == "n" then
			set_focus(state, "dock.composer")
			return true
		elseif k.name == "space" then
			local sel = ensure_selection(state, collect_visible(state))
			if sel and sel.source == "active" then
				store.toggle_item(sel.tab_key, sel.item.id)
				notify_other_panels(cx.pane)
				cx:open("todo://chrome")
				return true
			end
			return false
		elseif k.name == "e" then
			local sel = ensure_selection(state, collect_visible(state))
			if sel and sel.source == "active" then
				open_detail_active(state, sel.tab_key, sel.item, true)
				return true
			end
			return false
		elseif k.name == "p" then
			local sel = ensure_selection(state, collect_visible(state))
			if sel and sel.source == "active" then
				store.cycle_priority(sel.tab_key, sel.item.id)
				notify_other_panels(cx.pane)
				return true
			end
			return false
		elseif k.shift and k.name == "k" then
			if (state.view_mode == "tab" and state.tab_sort ~= "manual")
				or (state.view_mode == "all" and state.all_sort ~= "grouped")
			then
				return false
			end
			local sel = ensure_selection(state, collect_visible(state))
			if sel and sel.source == "active" and store.move_item(sel.tab_key, sel.item.id, -1, state.pin_pending) then
				notify_other_panels(cx.pane)
				return true
			end
			return false
		elseif k.shift and k.name == "j" then
			if (state.view_mode == "tab" and state.tab_sort ~= "manual")
				or (state.view_mode == "all" and state.all_sort ~= "grouped")
			then
				return false
			end
			local sel = ensure_selection(state, collect_visible(state))
			if sel and sel.source == "active" and store.move_item(sel.tab_key, sel.item.id, 1, state.pin_pending) then
				notify_other_panels(cx.pane)
				return true
			end
			return false
		elseif k.name == "d" or k.name == "x" or k.name == "delete" or k.name == "backspace" then
			local sel = ensure_selection(state, collect_visible(state))
			if sel and sel.source == "active" then
				archive_by_ref(state, sel.ref)
				return true
			end
			return false
		elseif k.name == "u" then
			return undo_last_archive(state)
		elseif k.name == "c" then
			local archived_n = if state.view_mode == "all"
				then store.archive_all_done()
				else store.archive_done(state.tab_key)
			if archived_n > 0 then
				notify_other_panels(cx.pane)
				cx:open("todo://chrome")
				cx:toast("info", string.format("已归档 %d 条已完成待办", archived_n))
				return true
			end
			return false
		elseif k.name == "g" then
			local sel = ensure_selection(state, collect_visible(state))
			if sel and sel.tab_open and sel.tab_id then
				cx:open("todo://jump/" .. tostring(sel.tab_id))
				return true
			end
			return false
		elseif k.name == "q" or k.name == "escape" then
			state.stopped = true
			open_panels[cx.pane] = nil
			cx:exit(0)
			return false
		end

		return false
	end,

	event = function(state: PanelState, ev: UiEvent, cx: BlockCx)
		-- Focus clicks on any editor
		if ev.ev == "focus" then
			if ev.id == "dock.composer" and not state.detail and not state.confirm then
				set_focus(state, "dock.composer")
			elseif ev.id == "layer.detail.edit_title" and state.detail and state.detail.editing then
				state.detail.active_field = "title"
				set_focus(state, "layer.detail.edit_title")
			elseif ev.id == "layer.detail.edit_detail" and state.detail and state.detail.editing then
				state.detail.active_field = "detail"
				set_focus(state, "layer.detail.edit_detail")
			end
			return
		end

		-- Native editor edits (`features = { "edit", "undo" }`)
		if ev.ev == "edit" then
			if ev.id == "dock.composer" then
				buf_apply_edit_event(state.draft_buf, ev, false)
				if state.focus_id ~= "dock.composer" then
					set_focus(state, "dock.composer")
				end
			elseif ev.id == "layer.detail.edit_title" and state.detail and state.detail.editing then
				buf_apply_edit_event(state.detail.title_buf, ev, true)
				state.detail.active_field = "title"
				if state.focus_id ~= "layer.detail.edit_title" then
					set_focus(state, "layer.detail.edit_title")
				end
			elseif ev.id == "layer.detail.edit_detail" and state.detail and state.detail.editing then
				buf_apply_edit_event(state.detail.detail_buf, ev, false)
				state.detail.active_field = "detail"
				if state.focus_id ~= "layer.detail.edit_detail" then
					set_focus(state, "layer.detail.edit_detail")
				end
			end
			return
		end

		-- Undo (`Ctrl+Z` / `Cmd+Z`): undo active editor buffer first, else undo last logical archive
		if ev.ev == "undo" then
			if state.focus_id == "dock.composer" then
				buf_undo(state.draft_buf)
			elseif state.focus_id == "layer.detail.edit_title" and state.detail and state.detail.editing then
				buf_undo(state.detail.title_buf)
			elseif state.focus_id == "layer.detail.edit_detail" and state.detail and state.detail.editing then
				buf_undo(state.detail.detail_buf)
			elseif not state.detail and not state.confirm then
				undo_last_archive(state)
			end
			return
		end

		-- Segmented/underline tab selection
		if ev.ev == "select" then
			local id = ev.id or ""
			if id == "main.mode_tabs" and (ev.item == "tab" or ev.item == "all" or ev.item == "archive") then
				state.view_mode = ev.item
				state.composer_tab_key = nil
				if state.view_mode == "archive" and state.focus_id == "dock.composer" then
					set_focus(state, nil)
				end
			elseif
				string.sub(id, -12) == ".filter_tabs"
				and (ev.item == "all" or ev.item == "pending" or ev.item == "done")
			then
				state.filter = ev.item
			elseif
				string.sub(id, -14) == ".tab_sort_tabs"
				and (ev.item == "manual" or ev.item == "created_desc" or ev.item == "created_asc")
			then
				state.tab_sort = ev.item
			elseif
				string.sub(id, -10) == ".sort_tabs"
				and (ev.item == "grouped" or ev.item == "created_desc" or ev.item == "created_asc")
			then
				state.all_sort = ev.item
			end
			return
		end

		-- Checkbox toggle (list rows and detail overlay)
		if ev.ev == "change" then
			if type(ev.value) == "string" then
				local tk, id = split_ref(ev.value)
				if tk and id then
					state.selected_ref = ev.value
					store.toggle_item(tk, id)
					notify_other_panels(cx.pane)
					cx:open("todo://chrome")
				end
			end
			return
		end

		if ev.ev ~= "action" then
			return
		end

		local act = ev.act
		local val = ev.value

		-- Window <-> Host clipboard bridge responses
		if type(act) == "string" and string.sub(act, 1, 5) == "clip_" then
			if handle_clip_bridge_action(state, act, val, ev.window) then
				return
			end
		end

		-- Cross-VM sync events dispatched by window.luau
		if act == "sync_pane" and type(val) == "table" then
			if type(val.tab_key) == "string" and val.tab_key ~= "" then
				state.tab_key = val.tab_key
			end
			if val.mode == "tab" or val.mode == "all" or val.mode == "archive" then
				state.view_mode = val.mode
			end
			if val.focus_input == true and state.view_mode ~= "archive" then
				set_focus(state, "dock.composer", true)
			end
			return
		elseif act == "refresh" then
			return
		end

		-- Draft attachment remove (`×` on attachment tile/pill)
		if act == "remove" and type(ev.id) == "string" then
			local hash = string.match(ev.id, "dimg_([0-9a-f]+)$")
			if hash then
				for i, img in state.draft_images do
					if img.hash == hash then
						table.remove(state.draft_images, i)
						store.gc_images({ img }, protected_draft_hashes())
						break
					end
				end
				return
			end
		end

		-- Composer & UI controls
		if act == "submit" then
			submit_composer(state)
			set_focus(state, "dock.composer")
		elseif act == "focus_composer" then
			if state.view_mode == "archive" then
				state.view_mode = "tab"
			end
			set_focus(state, "dock.composer", true)
		elseif act == "toggle_pin_pending" then
			state.pin_pending = not state.pin_pending
		elseif act == "reset_target" then
			state.composer_tab_key = nil
			set_focus(state, "dock.composer")
		elseif act == "target_tab" and type(val) == "string" then
			state.composer_tab_key = val
			set_focus(state, "dock.composer")
		elseif act == "filter_reset" then
			state.filter = "all"
		elseif act == "undo_archive" then
			undo_last_archive(state)
		elseif act == "archive_tab_done" then
			local n = store.archive_done(state.tab_key)
			if n > 0 then
				notify_other_panels(cx.pane)
				cx:open("todo://chrome")
				cx:toast("info", string.format("已归档 %d 条已完成待办", n))
			end
		elseif act == "archive_all_done" then
			local n = store.archive_all_done()
			if n > 0 then
				notify_other_panels(cx.pane)
				cx:open("todo://chrome")
				cx:toast("info", string.format("已归档 %d 条已完成待办", n))
			end
		elseif act == "select" and type(val) == "string" then
			state.selected_ref = val
			if state.focus_id == "dock.composer" and state.draft_buf.text == "" and #state.draft_images == 0 then
				set_focus(state, nil)
			end
		elseif act == "toggle" and type(val) == "string" then
			local tk, id = split_ref(val)
			if tk and id then
				state.selected_ref = val
				store.toggle_item(tk, id)
				notify_other_panels(cx.pane)
				cx:open("todo://chrome")
			end
		elseif act == "open_detail" and type(val) == "string" then
			local tk, id = split_ref(val)
			if tk and id then
				local it = store.get_item(tk, id)
				if it then
					open_detail_active(state, tk, it, false)
				end
			end
		elseif act == "open_arch_detail" and type(val) == "string" then
			local arch = store.get_archived_item(val)
			if arch then
				open_detail_archive(state, arch)
			end
		elseif act == "edit" and type(val) == "string" then
			local tk, id = split_ref(val)
			if tk and id then
				local it = store.get_item(tk, id)
				if it then
					open_detail_active(state, tk, it, true)
				end
			end
		elseif act == "enter_detail_edit" then
			enter_detail_edit(state)
		elseif act == "cancel_detail_edit" then
			cancel_detail_edit(state)
		elseif act == "save_detail_edit" then
			save_detail_edit(state)
		elseif act == "close_detail" then
			close_detail(state)
		elseif act == "paste_img_composer" then
			start_paste_image(state, "composer", nil, nil, ev.window)
		elseif act == "paste_img_detail_view" and state.detail and state.detail.source == "active" then
			start_paste_image(state, "detail_view", state.detail.tab_key, state.detail.item_id, ev.window)
		elseif act == "paste_img_detail_edit" and state.detail and state.detail.editing then
			start_paste_image(state, "detail_edit", state.detail.tab_key, state.detail.item_id, ev.window)
		elseif act == "paste_img_item" and type(val) == "string" then
			local tk, id = split_ref(val)
			if tk and id then
				start_paste_image(state, "item", tk, id, ev.window)
			end
		elseif act == "copy_img" and type(val) == "string" then
			local found: TodoImage? = nil
			if state.detail then
				if state.detail.editing then
					for _, img in state.detail.edit_images do
						if img.hash == val then
							found = img
							break
						end
					end
				elseif state.detail.source == "active" then
					local it = store.get_item(state.detail.tab_key, state.detail.item_id)
					if it then
						for _, img in it.images do
							if img.hash == val then
								found = img
								break
							end
						end
					end
				else
					local arch = store.get_archived_item(state.detail.item_id)
					if arch then
						for _, img in arch.images do
							if img.hash == val then
								found = img
								break
							end
						end
					end
				end
			end
			if found then
				start_copy_image(state, found, ev.window)
			end
		elseif act == "remove_detail_img" and type(val) == "string" and state.detail and state.detail.source == "active" then
			if store.remove_item_image(state.detail.tab_key, state.detail.item_id, val, protected_draft_hashes()) then
				notify_other_panels(cx.pane)
				cx:toast("info", "已移除图片")
			end
		elseif act == "remove_edit_img" and type(val) == "string" and state.detail and state.detail.editing then
			for i, img in state.detail.edit_images do
				if img.hash == val then
					table.remove(state.detail.edit_images, i)
					store.gc_images({ img }, protected_draft_hashes())
					break
				end
			end
		elseif act == "prio" and type(val) == "string" then
			local tk, id = split_ref(val)
			if tk and id then
				store.cycle_priority(tk, id)
				notify_other_panels(cx.pane)
			end
		elseif (act == "prio_high" or act == "prio_normal" or act == "prio_low") and type(val) == "string" then
			local tk, id = split_ref(val)
			if tk and id then
				local p: Priority = if act == "prio_high"
					then "high"
					elseif act == "prio_low" then "low"
					else "normal"
				store.set_priority(tk, id, p)
				notify_other_panels(cx.pane)
			end
		elseif (act == "move_up" or act == "move_down") and type(val) == "string" then
			if (state.view_mode == "tab" and state.tab_sort ~= "manual")
				or (state.view_mode == "all" and state.all_sort ~= "grouped")
			then
				return
			end
			local tk, id = split_ref(val)
			if tk and id then
				store.move_item(tk, id, if act == "move_up" then -1 else 1, state.pin_pending)
				notify_other_panels(cx.pane)
			end
		elseif act == "copy_text" and type(val) == "string" then
			local tk, id = split_ref(val)
			if tk and id then
				local it = store.get_item(tk, id)
				if it then
					local md = format_item_markdown(it)
					cx:copy(md)
					cx:toast("info", "已复制待办内容", it.title)
				end
			end
		elseif act == "copy_arch_text" and type(val) == "string" then
			local arch = store.get_archived_item(val)
			if arch then
				local md = format_item_markdown(arch :: any)
				cx:copy(md)
				cx:toast("info", "已复制归档待办内容", arch.title)
			end
		elseif act == "move_here" and type(val) == "string" then
			local tk, id = split_ref(val)
			if tk and id and store.move_item_to_tab(tk, id, state.tab_key) then
				state.selected_ref = make_ref(state.tab_key, id)
				notify_other_panels(cx.pane)
				cx:open("todo://chrome")
			end
		elseif act == "adopt_tab" and type(val) == "string" then
			local moved = store.adopt_tab_items(val, state.tab_key)
			if moved > 0 then
				cx:toast("success", string.format("已移入 %d 条待办到当前标签页", moved))
				notify_other_panels(cx.pane)
				cx:open("todo://chrome")
			end
		elseif act == "archive_tab_group" and type(val) == "string" then
			local n = store.archive_tab_group(val)
			notify_other_panels(cx.pane)
			cx:open("todo://chrome")
			if n > 0 then
				cx:toast("info", string.format("已归档该标签页的 %d 条待办", n))
			end
		elseif act == "archive" and type(val) == "string" then
			archive_by_ref(state, val)
		elseif act == "restore_arch" and type(val) == "string" then
			restore_archived_by_id(state, val)
		elseif act == "ask_purge_one" and type(val) == "string" then
			local arch = store.get_archived_item(val)
			if arch then
				state.confirm = {
					kind = "purge_one",
					item_id = arch.id,
					title = "彻底删除已归档待办？",
					message = string.format("「%s」及其独享图片附件将被永久删除，无法恢复。", arch.title),
				}
			end
		elseif act == "ask_purge_all" then
			local n = #store.get_archive()
			if n > 0 then
				state.confirm = {
					kind = "purge_all",
					item_id = nil,
					title = string.format("清空全部 %d 条归档？", n),
					message = "所有已归档待办及其独享图片附件将被永久删除，无法恢复。",
				}
			end
		elseif act == "confirm_cancel" then
			state.confirm = nil
		elseif act == "confirm_ok" and state.confirm then
			local c = state.confirm
			state.confirm = nil
			if c.kind == "purge_one" and c.item_id then
				if store.purge_archived(c.item_id, protected_draft_hashes()) then
					if state.detail and state.detail.source == "archive" and state.detail.item_id == c.item_id then
						close_detail(state)
					end
					notify_other_panels(cx.pane)
					cx:toast("info", "已彻底删除待办")
				end
			elseif c.kind == "purge_all" then
				local n = store.purge_all_archived(protected_draft_hashes())
				if state.detail and state.detail.source == "archive" then
					close_detail(state)
				end
				if n > 0 then
					notify_other_panels(cx.pane)
					cx:toast("info", string.format("已彻底清空 %d 条归档待办", n))
				end
			end
		elseif act == "jump" and type(val) == "string" then
			cx:open("todo://jump/" .. val)
		end
	end,

	save = function(state: PanelState): any
		return {
			tab_key = state.tab_key,
			view_mode = state.view_mode,
			filter = state.filter,
			tab_sort = state.tab_sort,
			all_sort = state.all_sort,
			pin_pending = state.pin_pending,
		}
	end,
}

tern.on("unload", function()
	for req_id in clip_reqs do
		cleanup_clip_req(req_id)
	end
end)

tern.block.define("panel", panel_def)
