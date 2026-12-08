--!strict
-- Window entry:
-- - Binds TODO lists to Tern tabs and keeps tab metadata synchronized
-- - Provides palette commands, keybinds, status chrome, and widget integration (active items only, < 4 ms)
-- - Routes internal `todo://` actions including tab jumps and the desktop-to-host clipboard image bridge
--   (supports both local desktop A fast path and remote desktop B chunked transfer)

local clipboard = require("./clipboard")
local store = require("./store")

local IS_MAC = tern.runtime.os == "macos"
local CHORD_TOGGLE = if IS_MAC then "cmd+alt+t" else "ctrl+alt+t"
local CHORD_ALL = if IS_MAC then "cmd+alt+a" else "ctrl+alt+a"
local CHORD_ADD = if IS_MAC then "cmd+alt+n" else "ctrl+alt+n"

local PASTE_CHUNK_CHARS = 32768 -- 32 KiB base64 chunks from remote desktop B -> host A
local BRIDGE_CLEANUP_MS = 30000

type PendingPaste = {
	req_id: string,
	pane: number,
	path: string,
	name: string?,
	streaming: boolean,
	timer: TimerHandle?,
	stream_timer: TimerHandle?,
}

type PendingCopy = {
	req_id: string,
	pane: number,
	hash: string,
	ext: string,
	mime: string,
	chunks: { [number]: string },
	total: number,
	received: number,
	timer: TimerHandle?,
}

local pane_to_tab: { [number]: number } = {}
local tab_fallback_title: { [number]: string } = {}
local active_tab_id: number? = nil
local last_tabs_sig = ""
local known_panel_tabs: { [number]: string } = {}

local pending_pastes: { [string]: PendingPaste } = {}
local pending_copies: { [string]: PendingCopy } = {}

local function is_plugin_title(title: string): boolean
	return string.find(title, "^TODO") ~= nil
		or string.find(title, "^所有 TODO") ~= nil
		or string.find(title, "^已归档 TODO") ~= nil
end

local function cleanup_pending_paste(req_id: string, delete_file: boolean)
	local p = pending_pastes[req_id]
	if not p then
		return
	end
	pending_pastes[req_id] = nil
	if p.timer then
		p.timer:cancel()
	end
	if p.stream_timer then
		p.stream_timer:cancel()
	end
	if delete_file and p.path ~= "" then
		pcall(tern.fs.remove, p.path)
	end
end

local function cleanup_pending_copy(req_id: string)
	local c = pending_copies[req_id]
	if not c then
		return
	end
	pending_copies[req_id] = nil
	if c.timer then
		c.timer:cancel()
	end
end

local function send_pane_action(cx: WindowCx?, pane: number, act: string, value: any): (boolean, string?)
	if not cx then
		return false, "no window cx"
	end
	local ok, err = pcall(function()
		cx.session:event(pane, {
			ev = "action",
			id = "main",
			act = act,
			value = value,
		})
	end)
	if not ok then
		local err_s = tostring(err)
		if string.sub(act, 1, 5) == "clip_" then
			tern.log.warn(string.format("todo clip send_pane_action(%s, pane=%s) failed: %s", act, tostring(pane), err_s))
		end
		return false, err_s
	end
	return true, nil
end

local function reset_pending_paste_timer(entry: PendingPaste)
	if entry.timer then
		entry.timer:cancel()
	end
	local req_id = entry.req_id
	entry.timer = tern.timer(BRIDGE_CLEANUP_MS, function()
		cleanup_pending_paste(req_id, true)
	end)
end

local function reset_pending_copy_timer(entry: PendingCopy)
	if entry.timer then
		entry.timer:cancel()
	end
	local req_id = entry.req_id
	entry.timer = tern.timer(BRIDGE_CLEANUP_MS, function()
		cleanup_pending_copy(req_id)
	end)
end

local function session_names(cx: WindowCx): { [number]: string }
	local map: { [number]: string } = {}
	for _, s in cx.session:sessions() do
		map[s.id] = s.name
	end
	return map
end

local function resolve_active_tab(cx: WindowCx): number?
	local focused = cx.session:focused()
	if focused then
		local t = cx.session:tab_of(focused)
		if t then
			return t
		end
	end
	for _, s in cx.session:sessions() do
		if s.current and #s.tabs > 0 then
			return s.tabs[1]
		end
	end
	local all_tabs = cx.session:tabs()
	if #all_tabs > 0 then
		return all_tabs[1].id
	end
	return nil
end

local function refresh_open_panels(cx: WindowCx)
	for _, p in cx.session:panes() do
		if p.block == store.BLOCK_KIND and not p.parked then
			cx.session:event(p.pane, {
				ev = "action",
				id = "main",
				act = "refresh",
			})
		end
	end
end

-- Synchronizes window tab metadata into `tern.kv` when changed and ensures any open
-- `todo.panel` block knows which tab currently holds it (even if moved across tabs).
local function sync_tabs(cx: WindowCx, force_panel_refresh: boolean?, skip_pane_events: boolean?): number?
	local s_names = session_names(cx)
	local tabs = cx.session:tabs()
	local panes = cx.session:panes()
	local win_key = cx:window_key()

	local next_pane_map: { [number]: number } = {}
	for _, p in panes do
		local tid = p.tab or cx.session:tab_of(p.pane)
		if tid then
			next_pane_map[p.pane] = tid
		end
	end
	pane_to_tab = next_pane_map
	active_tab_id = resolve_active_tab(cx)

	-- For tabs whose focused pane is `todo.panel`, prefer another pane in the same tab for title/cwd.
	local fallback_title: { [number]: string } = {}
	local fallback_cwd: { [number]: string } = {}
	for _, p in panes do
		local tid = next_pane_map[p.pane]
		if tid and p.block ~= store.BLOCK_KIND and not p.parked then
			if not fallback_title[tid] and p.title ~= "" then
				fallback_title[tid] = p.title
			end
			if not fallback_cwd[tid] and p.cwd and p.cwd ~= "" then
				fallback_cwd[tid] = p.cwd
			end
		end
	end
	tab_fallback_title = fallback_title

	local metas: { store.TabMeta } = {}
	local sig_parts: { string } = { win_key }
	local now_s = os.time()

	for _, t in tabs do
		local key = store.tab_key(t.id)
		local title = t.title
		local cwd = t.cwd
		if t.program == store.BLOCK_KIND or is_plugin_title(title) then
			title = fallback_title[t.id] or title
			cwd = fallback_cwd[t.id] or cwd
		end
		local s_name = s_names[t.session]
		metas[#metas + 1] = {
			key = key,
			tab_id = t.id,
			window_key = win_key,
			session = s_name,
			position = t.position,
			name = t.name,
			title = title,
			cwd = if cwd and cwd ~= "" then cwd else nil,
			open = true,
			updated_at = now_s,
		}
		sig_parts[#sig_parts + 1] = table.concat({
			tostring(t.id),
			s_name or "",
			tostring(t.position),
			t.name or "",
			title,
			cwd or "",
		}, "\31")
	end

	local sig = table.concat(sig_parts, "\30")
	local tabs_changed = sig ~= last_tabs_sig
	if tabs_changed then
		last_tabs_sig = sig
		store.sync_window_tabs(win_key, metas)
	end

	local seen_panels: { [number]: boolean } = {}
	for _, p in panes do
		if p.block == store.BLOCK_KIND and not p.parked then
			seen_panels[p.pane] = true
			if p.exited ~= nil then
				continue
			end
			local tid = next_pane_map[p.pane]
			if tid then
				local tk = store.tab_key(tid)
				if known_panel_tabs[p.pane] ~= tk then
					known_panel_tabs[p.pane] = tk
					if not skip_pane_events then
						send_pane_action(cx, p.pane, "sync_pane", { tab_key = tk })
					end
				elseif not skip_pane_events and (tabs_changed or force_panel_refresh) then
					send_pane_action(cx, p.pane, "refresh", nil)
				end
			end
		end
	end
	for pane_id in known_panel_tabs do
		if not seen_panels[pane_id] then
			known_panel_tabs[pane_id] = nil
		end
	end

	return active_tab_id
end

local function find_panel_in_tab(cx: WindowCx, tab_id: number): PaneInfo?
	for _, p in cx.session:panes() do
		if p.block == store.BLOCK_KIND and not p.parked then
			local tid = p.tab or cx.session:tab_of(p.pane)
			if tid == tab_id then
				return p
			end
		end
	end
	return nil
end

local function find_tiled_anchor(cx: WindowCx, tab_id: number, exclude_pane: number?): number?
	local focused = cx.session:focused()
	if focused and focused ~= exclude_pane then
		local p = cx.session:pane(focused)
		if p and not p.floating and not p.parked and (p.tab or cx.session:tab_of(focused)) == tab_id then
			return focused
		end
	end
	for _, p in cx.session:panes() do
		if p.pane ~= exclude_pane and not p.floating and not p.parked then
			local tid = p.tab or cx.session:tab_of(p.pane)
			if tid == tab_id then
				return p.pane
			end
		end
	end
	return nil
end

local function open_or_toggle_panel(cx: WindowCx, mode: "tab" | "all" | "archive", toggle_close: boolean)
	local tab_id = sync_tabs(cx, false, true)
	if not tab_id then
		cx:toast("error", "TODO", "未找到当前活动的标签页")
		return
	end
	local tab_key = store.tab_key(tab_id)
	local existing = find_panel_in_tab(cx, tab_id)

	if existing then
		if toggle_close and existing.focused then
			cx.layout:close(existing.pane)
			return
		end
		known_panel_tabs[existing.pane] = tab_key
		cx.session:event(existing.pane, {
			ev = "action",
			id = "main",
			act = "sync_pane",
			value = {
				tab_key = tab_key,
				mode = mode,
				focus_input = mode == "tab",
			},
		})
		cx.layout:focus(existing.pane)
		return
	end

	local anchor = find_tiled_anchor(cx, tab_id, nil)
	local ratio = if mode == "tab" then 0.34 else 0.40
	local created = if anchor
		then cx:new_block(store.BLOCK_KIND, { tab_key, mode }, "beside", {
			target = anchor,
			dir = "right",
			ratio = ratio,
			focus = true,
		})
		else cx:new_block(store.BLOCK_KIND, { tab_key, mode }, "beside")

	if not created then
		cx:toast("error", "TODO", "无法打开 TODO 面板，请确认当前主机已加载 todo 插件")
		return
	end
	known_panel_tabs[created] = tab_key
end

local function toggle_floating_panel(cx: WindowCx)
	local tab_id = sync_tabs(cx)
	if not tab_id then
		return
	end
	local tab_key = store.tab_key(tab_id)
	local existing = find_panel_in_tab(cx, tab_id)
	if existing and existing.floating and existing.focused then
		cx.layout:close(existing.pane)
		return
	end

	local anchor = find_tiled_anchor(cx, tab_id, if existing then existing.pane else nil)
	local panel_pane: number? = if existing then existing.pane else nil
	if not panel_pane then
		panel_pane = if anchor
			then cx.layout:split(anchor, "right", { block = store.BLOCK_KIND, args = { tab_key, "tab" } }, { focus = false })
			else cx:new_block(store.BLOCK_KIND, { tab_key, "tab" }, "beside")
	end
	if not panel_pane then
		cx:toast("error", "TODO", "无法打开悬浮待办面板")
		return
	end
	known_panel_tabs[panel_pane] = tab_key

	local info = cx.session:pane(panel_pane)
	if not info or not info.floating then
		if not anchor then
			anchor = cx.layout:split(panel_pane, "left", {}, { focus = false })
		end
		if anchor then
			local ok, err = cx.layout:float(panel_pane, anchor, "tr", { focus = true, size = { 48, 20 } })
			if not ok then
				cx:toast("error", "TODO", err or "无法切换为悬浮小窗，已保留为分屏面板")
			end
		end
	else
		cx.layout:focus(panel_pane)
	end
end

-- ============================================================================
-- Commands & Keybinds
-- ============================================================================

tern.command({
	id = "toggle",
	title = "TODO: 切换当前标签页待办面板",
	icon = "list-checks",
	group = "TODO",
	keys = { CHORD_TOGGLE },
	run = function(cx: WindowCx)
		open_or_toggle_panel(cx, "tab", true)
	end,
})

tern.command({
	id = "all",
	title = "TODO: 查看所有标签页 TODO",
	icon = "layers",
	group = "TODO",
	keys = { CHORD_ALL },
	run = function(cx: WindowCx)
		open_or_toggle_panel(cx, "all", false)
	end,
})

tern.command({
	id = "archive",
	title = "TODO: 查看已归档 TODO",
	icon = "inbox",
	group = "TODO",
	run = function(cx: WindowCx)
		open_or_toggle_panel(cx, "archive", false)
	end,
})

tern.command({
	id = "all_tab",
	title = "TODO: 在独立标签页打开所有 TODO",
	icon = "tabs-h",
	group = "TODO",
	run = function(cx: WindowCx)
		local tab_id = sync_tabs(cx)
		local tab_key = if tab_id then store.tab_key(tab_id) else "default"
		local pane = cx:new_block(store.BLOCK_KIND, { tab_key, "all" }, "tab")
		if not pane then
			cx:toast("error", "TODO", "无法创建所有 TODO 标签页")
		end
	end,
})

tern.command({
	id = "float",
	title = "TODO: 切换当前标签页悬浮待办小窗",
	icon = "pip",
	group = "TODO",
	run = function(cx: WindowCx)
		toggle_floating_panel(cx)
	end,
})

tern.command({
	id = "add",
	title = "TODO: 快速添加当前标签页待办…",
	icon = "plus",
	group = "TODO",
	keys = { CHORD_ADD },
	run = function(cx: WindowCx)
		local tab_id = sync_tabs(cx)
		if not tab_id then
			cx:toast("error", "TODO", "未找到当前活动的标签页")
			return
		end
		local tab_key = store.tab_key(tab_id)
		local label = store.tab_label(store.get_tab_meta(tab_key), tab_key)
		cx:prompt({
			placeholder = "添加待办到 " .. label .. "…",
			icon = "list-checks",
			action = "添加待办",
		}):next(function(text: string?, _err: string?, next_cx: WindowCx?)
			if not text or not next_cx then
				return
			end
			local title, detail = store.split_draft(text)
			local created = store.add_item(tab_key, title, detail, nil, "normal")
			if created then
				tern.chrome.refresh()
				refresh_open_panels(next_cx)
				next_cx:toast("success", "已添加到 " .. label, created.title)
			end
		end)
	end,
})

tern.command({
	id = "pick",
	title = "TODO: 搜索与快速勾选所有 TODO…",
	icon = "search",
	group = "TODO",
	run = function(cx: WindowCx)
		local tab_id = sync_tabs(cx)
		local cur_key = if tab_id then store.tab_key(tab_id) else nil
		local ov = store.overview(cur_key, false)
		if ov.total == 0 then
			cx:toast("info", "TODO", "所有标签页均暂无待办事项")
			return
		end
		local items: { PickItem } = {}
		for _, grp in ov.groups do
			local grp_head = if grp.is_current
				then grp.label .. "（当前）"
				elseif not grp.open then grp.label .. "（已关闭）"
				else grp.label
			for _, it in grp.items do
				local prefix = if it.priority == "high" and not it.done then "[紧急] " else ""
				local detail_parts: { string } = { if it.done then "已完成" else "待办" }
				if it.detail and it.detail ~= "" then
					detail_parts[#detail_parts + 1] = "含详情"
				end
				if #it.images > 0 then
					detail_parts[#detail_parts + 1] = string.format("%d 图", #it.images)
				end
				items[#items + 1] = {
					label = prefix .. it.title,
					detail = table.concat(detail_parts, " · "),
					group = grp_head,
					icon = if it.done then "check" else "list-checks",
					current = it.done,
					todo_tab_key = grp.key,
					todo_item_id = it.id,
				}
			end
		end
		cx:pick({
			items = items,
			placeholder = "搜索所有标签页的 TODO，按 Enter 切换完成状态…",
			icon = "list-checks",
			action = "切换完成状态",
		}):next(function(picked: PickItem?, _err: string?, next_cx: WindowCx?)
			if not picked or not next_cx then
				return
			end
			local tk = picked.todo_tab_key
			local id = picked.todo_item_id
			if type(tk) == "string" and type(id) == "string" then
				local updated = store.toggle_item(tk, id)
				if updated then
					tern.chrome.refresh()
					refresh_open_panels(next_cx)
					next_cx:toast(
						"info",
						if updated.done then "已完成待办" else "已重新打开待办",
						updated.title
					)
				end
			end
		end)
	end,
})

-- ============================================================================
-- Clipboard Bridge Handlers & Link Router (`todo://...`)
-- ============================================================================

local function start_paste_stream_to_host(entry: PendingPaste, cx: WindowCx)
	if entry.streaming then
		return
	end
	entry.streaming = true
	local ok_r, bytes_or_err = pcall(tern.fs.read, entry.path, store.MAX_IMAGE_BYTES)
	pcall(tern.fs.remove, entry.path)
	entry.path = ""
	if not ok_r or type(bytes_or_err) ~= "string" or #bytes_or_err == 0 then
		local pane = entry.pane
		local req_id = entry.req_id
		cleanup_pending_paste(req_id, false)
		local err_s = if type(bytes_or_err) == "string" then bytes_or_err else "读取本机剪贴板图片失败"
		if string.find(err_s, "large", 1, true) or string.find(err_s, "limit", 1, true) then
			err_s = "图片超过 12 MiB 上限"
		end
		send_pane_action(cx, pane, "clip_paste_err", { req_id = req_id, error = err_s })
		return
	end

	local b64 = tern.base64.encode(bytes_or_err)
	local total = math.max(1, math.ceil(#b64 / PASTE_CHUNK_CHARS))
	local idx = 1
	local req_id = entry.req_id
	local pane = entry.pane
	local fname = entry.name

	local function send_next(next_cx: WindowCx?)
		local cur = pending_pastes[req_id]
		if not cur then
			return
		end
		reset_pending_paste_timer(cur)
		local start_pos = (idx - 1) * PASTE_CHUNK_CHARS + 1
		local chunk = string.sub(b64, start_pos, start_pos + PASTE_CHUNK_CHARS - 1)
		local ok_send, send_err = send_pane_action(next_cx, pane, "clip_paste_chunk", {
			req_id = req_id,
			seq = idx,
			total = total,
			data = chunk,
			name = if idx == 1 then fname else nil,
		})
		if not ok_send then
			cleanup_pending_paste(req_id, false)
			if next_cx then
				send_pane_action(next_cx, pane, "clip_paste_err", {
					req_id = req_id,
					error = "发送图片分片失败：" .. tostring(send_err or "unknown"),
				})
			end
			return
		end
		idx += 1
		if idx <= total then
			cur.stream_timer = tern.timer(4, send_next)
		else
			cleanup_pending_paste(req_id, false)
		end
	end

	send_next(cx)
end

tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	if string.sub(link.url, 1, 7) ~= "todo://" then
		return nil
	end

	if link.url == "todo://chrome" then
		tern.chrome.refresh()
		return { handled = true }
	end

	local jump_raw = string.match(link.url, "^todo://jump/(.+)$")
	if jump_raw then
		local target_tab_id = tonumber(jump_raw)
		if target_tab_id then
			for _, t in cx.session:tabs() do
				if t.id == target_tab_id then
					cx.layout:focus(t.pane)
					return { handled = true }
				end
			end
		end
		cx:toast("info", "TODO", "目标标签页已关闭")
		return { handled = true }
	end

	-- Bridge: Host requests desktop clipboard image paste (`todo://clip/paste/<req_id>`)
	local paste_req = string.match(link.url, "^todo://clip/paste/([A-Za-z0-9_%-]+)$")
	if paste_req then
		local target_pane = link.pane
		send_pane_action(cx, target_pane, "clip_ack", {
			req_id = paste_req,
		})
		clipboard.capture_image(function(tmp_path: string?, file_name: string?, err: string?, next_cx: WindowCx?)
			local active_cx = next_cx or cx
			if not tmp_path then
				send_pane_action(active_cx, target_pane, "clip_paste_err", {
					req_id = paste_req,
					error = err or "剪贴板中没有图片",
				})
				return
			end
			local entry: PendingPaste = {
				req_id = paste_req,
				pane = target_pane,
				path = tmp_path,
				name = file_name,
				streaming = false,
				timer = nil,
				stream_timer = nil,
			}
			reset_pending_paste_timer(entry)
			pending_pastes[paste_req] = entry
			send_pane_action(active_cx, target_pane, "clip_paste_ready", {
				req_id = paste_req,
				path = tmp_path,
				name = file_name,
			})
		end)
		return { handled = true }
	end

	-- Bridge: Local host already consumed temp file (`todo://clip/paste_done/<req_id>`)
	local paste_done = string.match(link.url, "^todo://clip/paste_done/([A-Za-z0-9_%-]+)$")
	if paste_done then
		cleanup_pending_paste(paste_done, false)
		return { handled = true }
	end

	-- Bridge: Remote host A asks desktop B to stream temp file in chunks (`todo://clip/paste_stream/<req_id>`)
	local paste_stream = string.match(link.url, "^todo://clip/paste_stream/([A-Za-z0-9_%-]+)$")
	if paste_stream then
		local entry = pending_pastes[paste_stream]
		if entry then
			start_paste_stream_to_host(entry, cx)
		end
		return { handled = true }
	end

	-- Bridge: Host asks desktop to write image to local clipboard (`todo://clip/copy/<req_id>/<hash>/<ext>`)
	local copy_req, copy_hash, copy_ext =
		string.match(link.url, "^todo://clip/copy/([A-Za-z0-9_%-]+)/([0-9a-f]+)/([a-z0-9]+)$")
	if copy_req and copy_hash and copy_ext then
		local target_pane = link.pane
		send_pane_action(cx, target_pane, "clip_ack", {
			req_id = copy_req,
		})
		local mime = clipboard.mime_from_ext(copy_ext)
		local local_path = store.image_path_for(copy_hash, copy_ext)
		if local_path and tern.fs.exists(local_path) then
			-- Fast path (local desktop A): write image file directly into system clipboard
			clipboard.write_image_from_file(local_path, mime, false, function(ok: boolean, err: string?, next_cx: WindowCx?)
				local active_cx = next_cx or cx
				if ok then
					send_pane_action(active_cx, target_pane, "clip_copy_done", {
						req_id = copy_req,
						remote = false,
					})
				else
					send_pane_action(active_cx, target_pane, "clip_copy_err", {
						req_id = copy_req,
						error = err or "写入剪贴板失败",
					})
				end
			end)
		else
			-- Remote desktop B path: request chunked base64 transfer from host A
			local entry: PendingCopy = {
				req_id = copy_req,
				pane = target_pane,
				hash = copy_hash,
				ext = copy_ext,
				mime = mime,
				chunks = {},
				total = 0,
				received = 0,
				timer = nil,
			}
			reset_pending_copy_timer(entry)
			pending_copies[copy_req] = entry
			send_pane_action(cx, target_pane, "clip_copy_need_chunks", {
				req_id = copy_req,
			})
		end
		return { handled = true }
	end

	-- Bridge: Remote desktop B receives URL-safe base64 chunk from host A
	local chunk_req, idx_s, total_s, b64_part =
		string.match(link.url, "^todo://clip/chunk/([A-Za-z0-9_%-]+)/(%d+)/(%d+)/([A-Za-z0-9_%-]+)$")
	if chunk_req and idx_s and total_s and b64_part then
		local entry = pending_copies[chunk_req]
		if not entry then
			return { handled = true }
		end
		local idx = tonumber(idx_s)
		local total = tonumber(total_s)
		if not idx or not total or idx < 1 or total < 1 or idx > total then
			local pane = entry.pane
			cleanup_pending_copy(chunk_req)
			send_pane_action(cx, pane, "clip_copy_err", { req_id = chunk_req, error = "收到无效的图片分片" })
			return { handled = true }
		end
		reset_pending_copy_timer(entry)
		entry.total = total
		if entry.chunks[idx] == nil then
			entry.chunks[idx] = b64_part
			entry.received += 1
		end
		if entry.received >= total then
			local ordered: { string } = table.create(total)
			for i = 1, total do
				local part = entry.chunks[i]
				if not part then
					local pane = entry.pane
					cleanup_pending_copy(chunk_req)
					send_pane_action(cx, pane, "clip_copy_err", { req_id = chunk_req, error = "图片传输分片缺失" })
					return { handled = true }
				end
				ordered[i] = part
			end
			local pane = entry.pane
			local mime = entry.mime
			local ext = entry.ext
			cleanup_pending_copy(chunk_req)

			local ok_dec, raw_bytes = pcall(tern.base64.decode, table.concat(ordered))
			if not ok_dec or type(raw_bytes) ~= "string" then
				send_pane_action(cx, pane, "clip_copy_err", { req_id = chunk_req, error = "图片解码失败" })
				return { handled = true }
			end
			clipboard.write_image(raw_bytes, mime, ext, function(ok: boolean, err: string?, next_cx: WindowCx?)
				local active_cx = next_cx or cx
				if ok then
					send_pane_action(active_cx, pane, "clip_copy_done", {
						req_id = chunk_req,
						remote = true,
					})
				else
					send_pane_action(active_cx, pane, "clip_copy_err", {
						req_id = chunk_req,
						error = err or "写入本机剪贴板失败",
					})
				end
			end)
		end
		return { handled = true }
	end

	local abort_req = string.match(link.url, "^todo://clip/copy_abort/([A-Za-z0-9_%-]+)$")
	if abort_req then
		cleanup_pending_copy(abort_req)
		return { handled = true }
	end

	-- Swallow any unknown `todo://` internal URL so OS URL handlers never see it.
	return { handled = true }
end)

-- ============================================================================
-- Window Lifecycle Hooks
-- ============================================================================

tern.on("window_start", function(cx: WindowCx)
	sync_tabs(cx, true)
	tern.chrome.refresh()
end)

tern.on("focus", function(ev: { pane: number, tab: number }, cx: WindowCx)
	active_tab_id = ev.tab
	pane_to_tab[ev.pane] = ev.tab
	sync_tabs(cx)
	tern.chrome.refresh()
end)

tern.on("tab_created", function(_ev: { tab: number }, cx: WindowCx)
	sync_tabs(cx, true)
	tern.chrome.refresh()
end)

tern.on("tab_closed", function(ev: { tab: number }, cx: WindowCx)
	store.mark_tab_closed(ev.tab)
	sync_tabs(cx, true)
	tern.chrome.refresh()
end)

tern.on("pane_created", function(_ev: { pane: number }, cx: WindowCx)
	sync_tabs(cx)
	tern.chrome.refresh()
end)

tern.on("pane_closed", function(ev: { pane: number }, cx: WindowCx)
	known_panel_tabs[ev.pane] = nil
	pane_to_tab[ev.pane] = nil
	sync_tabs(cx)
	tern.chrome.refresh()
end)

tern.on("float_moved", function(_ev: FloatMovedEvent, cx: WindowCx)
	sync_tabs(cx)
end)

tern.on("cwd", function(_ev: { pane: number, path: string }, cx: WindowCx)
	sync_tabs(cx)
end)

tern.on("title", function(_ev: { pane: number, title: string }, cx: WindowCx)
	sync_tabs(cx)
	tern.chrome.refresh()
end)

tern.on("session_ended", function(_ev: SessionEndedEvent, cx: WindowCx)
	sync_tabs(cx, true)
	tern.chrome.refresh()
end)

tern.on("unload", function()
	for req_id in pending_pastes do
		cleanup_pending_paste(req_id, true)
	end
	for req_id in pending_copies do
		cleanup_pending_copy(req_id)
	end
end)

-- ============================================================================
-- Status Bar Segment & Widget Bar Integration (pure, fast < 1 ms, active only)
-- ============================================================================

local function shorten_text(s: string, max_chars: number): string
	if utf8.len(s) == nil then
		return if #s > max_chars then string.sub(s, 1, max_chars) .. "…" else s
	end
	local count = 0
	for byte_pos in utf8.codes(s) do
		count += 1
		if count > max_chars then
			return string.sub(s, 1, byte_pos - 1) .. "…"
		end
	end
	return s
end

tern.chrome.tab_title(function(tab: TabInfo): string?
	if tab.name and tab.name ~= "" then
		return nil
	end
	if tab.program == store.BLOCK_KIND or is_plugin_title(tab.title) then
		return tab_fallback_title[tab.id]
	end
	return nil
end)

tern.chrome.status(function(pane: StatusPaneInfo): { StatusSegment }?
	local tab_id = pane.tab or pane_to_tab[pane.pane] or active_tab_id
	if not tab_id then
		return nil
	end
	local total, pending, done, first_pending = store.tab_counts(store.tab_key(tab_id))
	if total == 0 then
		return nil
	end
	if pending == 0 then
		return {
			{
				text = string.format("%d/%d 完成", done, total),
				icon = "check",
				tone = "success",
				command = "plugin.todo.toggle",
			},
		}
	end
	local preview = if first_pending then " · " .. shorten_text(first_pending, 18) else ""
	return {
		{
			text = string.format("%d/%d%s", done, total, preview),
			icon = "list-checks",
			tone = "accent",
			command = "plugin.todo.toggle",
		},
	}
end)

if tern.chrome.widget then
	tern.chrome.widget("tasks", {
		name = "标签页 TODO",
		description = "显示当前标签页的待办完成进度，点击打开 TODO 面板",
		icon = "list-checks",
		styles = { "text", "bar", "ring" },
		render = function(pane: StatusPaneInfo?): WidgetView?
			local tab_id = if pane then (pane.tab or pane_to_tab[pane.pane] or active_tab_id) else active_tab_id
			if not tab_id then
				return nil
			end
			local total, pending, done, first_pending = store.tab_counts(store.tab_key(tab_id))
			if total == 0 then
				return nil
			end
			local ratio = done / total
			if pending == 0 then
				return {
					text = string.format("%d/%d", done, total),
					icon = "check",
					tone = "success",
					title = "本标签页所有 TODO 已完成",
					command = "plugin.todo.toggle",
					value = 1,
				}
			end
			return {
				text = string.format("%d/%d", done, total),
				icon = "list-checks",
				tone = "accent",
				title = if first_pending then "下一项：" .. first_pending else "点击打开 TODO 面板",
				command = "plugin.todo.toggle",
				value = ratio,
			}
		end,
	})
end
