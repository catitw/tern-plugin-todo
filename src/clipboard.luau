--!strict
-- Cross-platform OS clipboard image read/write helper using temp files under `tern.plugin.data/tmp`
-- so binary PNG/JPEG/GIF/WebP/SVG bytes never pass through UTF-8-checked pipes or hang FDs.
-- Runs cleanly in both Window VM (local desktop A or remote desktop B) and Host VM (fallback).

local clipboard = {}

local MAX_IMAGE_BYTES = 12 * 1024 * 1024
local tmp_seq = 0

local function ensure_tmp_dir(): string
	local dir = tern.plugin.data .. "/tmp"
	pcall(tern.fs.mkdir, dir)
	return dir
end

function clipboard.make_tmp_path(prefix: string, ext: string?): string
	tmp_seq += 1
	local suffix = if ext and ext ~= "" then "." .. ext else ".bin"
	local nonce = (math.floor(tern.now() * 1000) + math.random(100000, 999999)) % 1000000
	return string.format("%s/%s_%d_%d_%06d%s", ensure_tmp_dir(), prefix, os.time(), tmp_seq, nonce, suffix)
end

local function trim(s: string): string
	return (string.gsub(s, "^%s*(.-)%s*$", "%1"))
end

function clipboard.mime_from_ext(ext: string): string
	local e = string.lower(ext)
	if e == "png" then
		return "image/png"
	elseif e == "jpg" or e == "jpeg" then
		return "image/jpeg"
	elseif e == "gif" then
		return "image/gif"
	elseif e == "webp" then
		return "image/webp"
	elseif e == "svg" then
		return "image/svg+xml"
	end
	return "application/octet-stream"
end

-- POSIX sh helper for Linux (Wayland wl-paste + X11 xclip fallback, plus uri-list / local path support).
local LINUX_READ_SH = [===[
OUT="$1"
have_cmd() { command -v "$1" >/dev/null 2>&1; }

copy_if_image_path() {
  raw="$1"
  p=$(printf '%s' "$raw" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e "s/^['\"]//" -e "s/['\"]$//")
  case "$p" in
    file://*)
      p="${p#file://}"
      p="${p#localhost}"
      if have_cmd python3; then
        p=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.argv[1]), end="")' "$p" 2>/dev/null || printf '%s' "$p")
      else
        p=$(printf '%s' "$p" | sed 's/%20/ /g')
      fi
      ;;
    \~/*)
      p="$HOME/${p#\~/}"
      ;;
  esac
  if [ -f "$p" ]; then
    lower=$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')
    case "$lower" in
      *.png|*.jpg|*.jpeg|*.gif|*.webp|*.svg)
        cp -- "$p" "$OUT" 2>/dev/null && [ -s "$OUT" ] && {
          base=$(basename -- "$p")
          printf 'OK:file:%s\n' "$base"
          return 0
        }
        ;;
    esac
  fi
  return 1
}

try_wayland() {
  [ -n "${WAYLAND_DISPLAY:-}" ] || return 1
  have_cmd wl-paste || return 1
  TYPES=$(wl-paste --list-types 2>/dev/null || true)
  [ -n "$TYPES" ] || return 1
  for m in image/png image/jpeg image/jpg image/webp image/gif image/svg+xml; do
    if printf '%s\n' "$TYPES" | grep -Fxq "$m"; then
      if wl-paste --no-newline --type "$m" > "$OUT" 2>/dev/null && [ -s "$OUT" ]; then
        printf 'OK:%s:\n' "$m"
        return 0
      fi
    fi
  done
  if printf '%s\n' "$TYPES" | grep -Fxq "text/uri-list"; then
    URI=$(wl-paste --no-newline --type text/uri-list 2>/dev/null | grep -v '^#' | head -n 1 || true)
    if [ -n "$URI" ] && copy_if_image_path "$URI"; then
      return 0
    fi
  fi
  TXT=$(wl-paste --no-newline --type text/plain 2>/dev/null | head -c 4096 || true)
  if [ -n "$TXT" ] && copy_if_image_path "$TXT"; then
    return 0
  fi
  return 1
}

try_x11() {
  [ -n "${DISPLAY:-}" ] || return 1
  have_cmd xclip || return 1
  TYPES=$(xclip -selection clipboard -t TARGETS -o 2>/dev/null || true)
  [ -n "$TYPES" ] || return 1
  for m in image/png image/jpeg image/jpg image/webp image/gif image/svg+xml; do
    if printf '%s\n' "$TYPES" | grep -Fxq "$m"; then
      if xclip -selection clipboard -t "$m" -o > "$OUT" 2>/dev/null && [ -s "$OUT" ]; then
        printf 'OK:%s:\n' "$m"
        return 0
      fi
    fi
  done
  if printf '%s\n' "$TYPES" | grep -Fxq "text/uri-list"; then
    URI=$(xclip -selection clipboard -t text/uri-list -o 2>/dev/null | grep -v '^#' | head -n 1 || true)
    if [ -n "$URI" ] && copy_if_image_path "$URI"; then
      return 0
    fi
  fi
  TXT=$(xclip -selection clipboard -o 2>/dev/null | head -c 4096 || true)
  if [ -n "$TXT" ] && copy_if_image_path "$TXT"; then
    return 0
  fi
  return 1
}

if try_wayland; then exit 0; fi
if try_x11; then exit 0; fi

if ! have_cmd wl-paste && ! have_cmd xclip; then
  printf 'ERR:未找到 wl-paste 或 xclip，请安装 wl-clipboard 或 xclip\n'
else
  printf 'ERR:剪贴板中没有图片或本地图片路径\n'
fi
exit 1
]===]

local LINUX_WRITE_SH = [===[
IN="$1"
MIME="$2"
have_cmd() { command -v "$1" >/dev/null 2>&1; }

if [ -n "${WAYLAND_DISPLAY:-}" ] && have_cmd wl-copy; then
  if wl-copy --type "$MIME" < "$IN" >/dev/null 2>&1; then
    exit 0
  fi
fi

if [ -n "${DISPLAY:-}" ] && have_cmd xclip; then
  if xclip -selection clipboard -t "$MIME" -i "$IN" </dev/null >/dev/null 2>&1; then
    exit 0
  fi
fi

if ! have_cmd wl-copy && ! have_cmd xclip; then
  printf '未找到 wl-copy 或 xclip，请安装 wl-clipboard 或 xclip\n' >&2
else
  printf '无法写入系统剪贴板（请确认 Wayland/X11 会话可用）\n' >&2
fi
exit 1
]===]

local MACOS_READ_SH = [===[
OUT="$1"
if command -v pngpaste >/dev/null 2>&1; then
  if pngpaste "$OUT" >/dev/null 2>&1 && [ -s "$OUT" ]; then
    printf 'OK:image/png:\n'
    exit 0
  fi
fi

if osascript -e 'on run argv' \
  -e 'set outPath to item 1 of argv' \
  -e 'set imgData to the clipboard as «class PNGf»' \
  -e 'set f to open for access (POSIX file outPath) with write permission' \
  -e 'set eof f to 0' \
  -e 'write imgData to f' \
  -e 'close access f' \
  -e 'end run' "$OUT" >/dev/null 2>&1 && [ -s "$OUT" ]; then
  printf 'OK:image/png:\n'
  exit 0
fi

TIFF_TMP="${OUT}.tiff"
if osascript -e 'on run argv' \
  -e 'set outPath to item 1 of argv' \
  -e 'set imgData to the clipboard as TIFF picture' \
  -e 'set f to open for access (POSIX file outPath) with write permission' \
  -e 'set eof f to 0' \
  -e 'write imgData to f' \
  -e 'close access f' \
  -e 'end run' "$TIFF_TMP" >/dev/null 2>&1 && [ -s "$TIFF_TMP" ]; then
  if sips -s format png "$TIFF_TMP" --out "$OUT" >/dev/null 2>&1 && [ -s "$OUT" ]; then
    rm -f "$TIFF_TMP"
    printf 'OK:image/png:\n'
    exit 0
  fi
  rm -f "$TIFF_TMP"
fi

TXT=$(pbpaste 2>/dev/null | head -c 4096 || true)
p=$(printf '%s' "$TXT" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e "s/^['\"]//" -e "s/['\"]$//")
case "$p" in
  \~/*) p="$HOME/${p#\~/}" ;;
esac
if [ -f "$p" ]; then
  lower=$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')
  case "$lower" in
    *.png|*.jpg|*.jpeg|*.gif|*.webp|*.svg)
      cp -- "$p" "$OUT" 2>/dev/null && [ -s "$OUT" ] && {
        printf 'OK:file:%s\n' "$(basename -- "$p")"
        exit 0
      }
      ;;
  esac
fi

printf 'ERR:剪贴板中没有图片或本地图片路径\n'
exit 1
]===]

local MACOS_WRITE_SH = [===[
IN="$1"
MIME="$2"
SRC="$IN"
CONV=""
if [ "$MIME" != "image/png" ] && command -v sips >/dev/null 2>&1; then
  CONV="${IN}.conv.png"
  if sips -s format png "$IN" --out "$CONV" >/dev/null 2>&1 && [ -s "$CONV" ]; then
    SRC="$CONV"
  fi
fi
osascript -e 'on run argv' \
  -e 'set inPath to item 1 of argv' \
  -e 'set the clipboard to (read (POSIX file inPath) as «class PNGf»)' \
  -e 'end run' "$SRC" >/dev/null 2>&1
RC=$?
[ -n "$CONV" ] && rm -f "$CONV"
exit $RC
]===]

-- PowerShell reads paths from environment variables to avoid `-Command` quoting/binding issues.
local WINDOWS_READ_PS = [===[
$OutPath = $env:TODO_CLIP_OUT
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$img = [System.Windows.Forms.Clipboard]::GetImage()
if ($null -ne $img) {
  $img.Save($OutPath, [System.Drawing.Imaging.ImageFormat]::Png)
  $img.Dispose()
  Write-Output "OK:image/png:"
  exit 0
}
$files = [System.Windows.Forms.Clipboard]::GetFileDropList()
if ($null -ne $files -and $files.Count -gt 0) {
  $f = $files[0]
  if ((Test-Path -LiteralPath $f -PathType Leaf) -and ($f -match '\.(png|jpe?g|gif|webp|svg)$')) {
    Copy-Item -LiteralPath $f -Destination $OutPath -Force
    Write-Output ("OK:file:" + [System.IO.Path]::GetFileName($f))
    exit 0
  }
}
Write-Output "ERR:剪贴板中没有图片或本地图片路径"
exit 1
]===]

local WINDOWS_WRITE_PS = [===[
$InPath = $env:TODO_CLIP_IN
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$img = [System.Drawing.Image]::FromFile($InPath)
$bmp = New-Object System.Drawing.Bitmap $img
$img.Dispose()
[System.Windows.Forms.Clipboard]::SetImage($bmp)
$bmp.Dispose()
]===]

-- Captures clipboard image into a temporary file under `<data>/tmp` and yields `(tmp_path, file_name, err, cx)`.
-- Caller owns removing `tmp_path` once consumed.
function clipboard.capture_image(cb: (tmp_path: string?, name: string?, err: string?, cx: WindowCx?) -> ())
	local os_name = tern.runtime.os
	if os_name == "ios" then
		cb(nil, nil, "iOS 暂不支持读取系统剪贴板图片", nil)
		return
	end

	local out_path = clipboard.make_tmp_path("clip_read", "img")
	local argv: { string }
	local opts: ProcessOptions = { timeout_ms = 8000 }
	if os_name == "linux" then
		argv = { "sh", "-c", LINUX_READ_SH, "todo-clip-read", out_path }
	elseif os_name == "macos" then
		argv = { "sh", "-c", MACOS_READ_SH, "todo-clip-read", out_path }
	elseif os_name == "windows" then
		argv = { "powershell", "-NoProfile", "-NonInteractive", "-STA", "-Command", WINDOWS_READ_PS }
		opts.env = { TODO_CLIP_OUT = out_path }
	else
		cb(nil, nil, "当前平台暂不支持剪贴板图片读取：" .. os_name, nil)
		return
	end

	local ok_spawn, spawn_err = pcall(function()
		tern.process.run(argv, opts, function(res: ProcessResult, cx: WindowCx?)
			local stdout = trim(res.stdout or "")
			if res.timed_out then
				pcall(tern.fs.remove, out_path)
				cb(nil, nil, "读取系统剪贴板超时", cx)
				return
			end
			if res.status ~= 0 then
				pcall(tern.fs.remove, out_path)
				local msg = string.match(stdout, "^ERR:(.+)$")
				if not msg or msg == "" then
					msg = trim(res.stderr or "")
				end
				if msg == "" then
					msg = "剪贴板中没有图片"
				end
				cb(nil, nil, msg, cx)
				return
			end

			if not tern.fs.exists(out_path) then
				cb(nil, nil, "读取剪贴板图片失败", cx)
				return
			end

			local file_name = string.match(stdout, "^OK:[^:]+:(.+)$")
			if file_name and trim(file_name) == "" then
				file_name = nil
			end
			cb(out_path, file_name, nil, cx)
		end)
	end)

	if not ok_spawn then
		pcall(tern.fs.remove, out_path)
		cb(nil, nil, "启动剪贴板读取进程失败：" .. tostring(spawn_err), nil)
	end
end

-- Reads clipboard image bytes directly into memory (enforces 12 MiB cap and deletes temp file).
function clipboard.read_image(cb: (bytes: string?, name: string?, err: string?, cx: WindowCx?) -> ())
	clipboard.capture_image(function(tmp_path: string?, name: string?, err: string?, cx: WindowCx?)
		if not tmp_path then
			cb(nil, nil, err or "剪贴板中没有图片", cx)
			return
		end
		local ok_read, bytes_or_err = pcall(tern.fs.read, tmp_path, MAX_IMAGE_BYTES)
		pcall(tern.fs.remove, tmp_path)
		if not ok_read or type(bytes_or_err) ~= "string" or #bytes_or_err == 0 then
			local err_str = if type(bytes_or_err) == "string" then bytes_or_err else "读取剪贴板图片失败"
			if string.find(err_str, "large", 1, true) or string.find(err_str, "limit", 1, true) then
				err_str = "图片超过 12 MiB 上限"
			end
			cb(nil, nil, err_str, cx)
			return
		end
		cb(bytes_or_err, name, nil, cx)
	end)
end

-- Writes an existing image file at `in_path` directly into the local system clipboard.
-- When `remove_after` is true, deletes `in_path` after the clipboard helper finishes.
function clipboard.write_image_from_file(
	in_path: string,
	mime: string,
	remove_after: boolean,
	cb: (ok: boolean, err: string?, cx: WindowCx?) -> ()
)
	local function cleanup()
		if remove_after then
			pcall(tern.fs.remove, in_path)
		end
	end

	local os_name = tern.runtime.os
	if os_name == "ios" then
		cleanup()
		cb(false, "iOS 暂不支持写入系统剪贴板图片", nil)
		return
	end

	local argv: { string }
	local opts: ProcessOptions = { timeout_ms = 8000 }
	if os_name == "linux" then
		argv = { "sh", "-c", LINUX_WRITE_SH, "todo-clip-write", in_path, mime }
	elseif os_name == "macos" then
		argv = { "sh", "-c", MACOS_WRITE_SH, "todo-clip-write", in_path, mime }
	elseif os_name == "windows" then
		argv = { "powershell", "-NoProfile", "-NonInteractive", "-STA", "-Command", WINDOWS_WRITE_PS }
		opts.env = { TODO_CLIP_IN = in_path }
	else
		cleanup()
		cb(false, "当前平台暂不支持剪贴板图片写入：" .. os_name, nil)
		return
	end

	local ok_spawn, spawn_err = pcall(function()
		tern.process.run(argv, opts, function(res: ProcessResult, cx: WindowCx?)
			cleanup()
			if res.timed_out then
				cb(false, "写入系统剪贴板超时", cx)
				return
			end
			if res.status ~= 0 then
				local msg = trim(res.stderr or "")
				if msg == "" then
					msg = "写入系统剪贴板失败"
				end
				cb(false, msg, cx)
				return
			end
			cb(true, nil, cx)
		end)
	end)

	if not ok_spawn then
		cleanup()
		cb(false, "启动剪贴板写入进程失败：" .. tostring(spawn_err), nil)
	end
end

-- Writes raw image bytes to a temporary file and copies it to the local system clipboard.
function clipboard.write_image(
	bytes: string,
	mime: string,
	ext: string,
	cb: (ok: boolean, err: string?, cx: WindowCx?) -> ()
)
	local in_path = clipboard.make_tmp_path("clip_write", ext)
	local ok_write, write_err = pcall(tern.fs.write, in_path, bytes)
	if not ok_write then
		cb(false, "写入临时图片失败：" .. tostring(write_err), nil)
		return
	end
	clipboard.write_image_from_file(in_path, mime, true, cb)
end

return clipboard
