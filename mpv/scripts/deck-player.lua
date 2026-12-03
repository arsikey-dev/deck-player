-- Deck Player — контроллер-ориентированный медиаплеер для Steam Deck (Game Mode).
-- Работает как скрипт mpv: браузер файлов с флешки/microSD, миниатюры,
-- продолжение просмотра, собственный оверлей плеера.

local mp = require "mp"
local utils = require "mp.utils"
local msg = require "mp.msg"
local options = require "mp.options"

local o = {
    roots = "",            -- дополнительные папки для главного экрана, через ';'
    thumbnails = true,     -- генерировать миниатюры
    thumb_workers = 2,     -- сколько миниатюр делать параллельно
    mpv_bin = "mpv",       -- бинарник mpv для генерации миниатюр
    font = "Noto Sans",
    accent = "#1A9FFF",
    seek_small = 10,
    seek_big = 60,
    slideshow = 5,         -- секунд на фото в слайд-шоу
    gamepad_bridge = true, -- читать геймпад через /dev/input (mpv из Flathub собран без SDL)
    python = "python3",
    receiver_port = 8765,  -- порт приёма файлов по Wi-Fi
}
options.read_options(o, "deck_player")

---------------------------------------------------------------------------
-- Утилиты
---------------------------------------------------------------------------

local HOME = os.getenv("HOME") or ""
local DATA_DIR = os.getenv("DECK_PLAYER_DATA")
    or ((os.getenv("XDG_DATA_HOME") or (HOME .. "/.local/share")) .. "/deck-player")
local THUMB_DIR = DATA_DIR .. "/thumbs"
local STATE_FILE = DATA_DIR .. "/state.json"

mp.command_native({ name = "subprocess", args = { "mkdir", "-p", THUMB_DIR },
    playback_only = false, capture_stdout = true, capture_stderr = true })

local function clamp(v, a, b) if v < a then return a elseif v > b then return b end return v end
local function round(x) return math.floor(x + 0.5) end
local function join(a, b) if a:sub(-1) == "/" then return a .. b end return a .. "/" .. b end
local function basename(p) return p:match("([^/]+)/*$") or p end
local function starts_with(s, p) return s:sub(1, #p) == p end
local function now() return mp.get_time() end

local function lower(s)
    s = s:lower()
    s = s:gsub("\208([\144-\175])", function(c)
        local b = c:byte()
        if b < 160 then return "\208" .. string.char(b + 32) end
        return "\209" .. string.char(b - 32)
    end)
    return (s:gsub("\208\129", "\209\145"))
end

local function upper(s)
    s = s:upper()
    s = s:gsub("\208([\176-\191])", function(c) return "\208" .. string.char(c:byte() - 32) end)
    s = s:gsub("\209([\128-\143])", function(c) return "\208" .. string.char(c:byte() + 32) end)
    return (s:gsub("\209\145", "\208\129"))
end

local function sort_key(name)
    return (lower(name):gsub("%d+", function(d) return ("0"):rep(math.max(0, 12 - #d)) .. d end))
end

local function plural(n, one, few, many)
    local n10, n100 = n % 10, n % 100
    if n10 == 1 and n100 ~= 11 then return one end
    if n10 >= 2 and n10 <= 4 and (n100 < 12 or n100 > 14) then return few end
    return many
end

local function fmt_size(n)
    if not n then return "" end
    local units = { "Б", "КБ", "МБ", "ГБ", "ТБ" }
    local i = 1
    while n >= 1024 and i < #units do n = n / 1024; i = i + 1 end
    local s = (i <= 2 or n >= 100) and string.format("%d", round(n)) or string.format("%.1f", n)
    return (s:gsub("%.", ",")) .. " " .. units[i]
end

local function fmt_time(t)
    if not t or t < 0 then t = 0 end
    t = math.floor(t)
    local h, m, s = math.floor(t / 3600), math.floor(t / 60) % 60, t % 60
    if h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
    return string.format("%d:%02d", m, s)
end

local function hash(s)
    local h1, h2 = 5381, 52711
    for i = 1, #s do
        local c = s:byte(i)
        h1 = (h1 * 33 + c) % 4294967296
        h2 = (h2 * 31 + c) % 4294967291
    end
    return string.format("%.0f_%.0f", h1, h2)
end

-- UTF-8: примерная ширина текста и обрезка с многоточием
local function utf8_iter(s) return s:gmatch("[%z\1-\127\194-\244][\128-\191]*") end

local function char_w(c)
    if #c == 1 then
        if c:match("[iljI%.,:;'|!%(%)%[%]]") then return 0.28 end
        if c == " " then return 0.27 end
        if c:match("[mwMW]") then return 0.86 end
        if c:match("%u") then return 0.66 end
        if c:match("%d") then return 0.57 end
        return 0.53
    end
    if c:byte() >= 0xE3 then return 1.0 end
    return 0.62
end

local function text_width(s, fs)
    local w = 0
    for c in utf8_iter(s) do w = w + char_w(c) end
    return w * fs
end

local function fit(s, fs, maxw)
    if text_width(s, fs) <= maxw then return s end
    local out, w = {}, text_width("…", fs)
    for c in utf8_iter(s) do
        local cw = char_w(c) * fs
        if w + cw > maxw then break end
        out[#out + 1] = c; w = w + cw
    end
    return (table.concat(out):gsub("%s+$", "")) .. "…"
end

local function wrap2(s, fs, maxw)
    if text_width(s, fs) <= maxw then return { s } end
    local line, rest = "", nil
    for word in s:gmatch("%S+") do
        if rest then rest = rest .. " " .. word
        else
            local cand = line == "" and word or (line .. " " .. word)
            if text_width(cand, fs) <= maxw or line == "" then
                if text_width(cand, fs) > maxw then return { fit(s, fs, maxw) } end
                line = cand
            else rest = word end
        end
    end
    if not rest then return { line } end
    return { line, fit(rest, fs, maxw) }
end

local function esc(s)
    s = tostring(s or "")
    s = s:gsub("\\", "\\\239\187\191"):gsub("{", "\\{"):gsub("\n", " ")
    return (s:gsub("^ ", "\\h"))
end

---------------------------------------------------------------------------
-- Состояние (прогресс просмотра, последняя папка, настройки)
---------------------------------------------------------------------------

local state = { progress = {}, watched = {}, books = {}, reader = {}, last_dir = nil, sort = 1, show_all = false, volume = nil }

local function load_state()
    local f = io.open(STATE_FILE, "r")
    if not f then return end
    local data = utils.parse_json(f:read("*a") or "")
    f:close()
    if type(data) == "table" then
        for k, v in pairs(data) do state[k] = v end
    end
    -- parse_json помечает таблицы как массивы; копируем в обычные словари
    local function as_map(t)
        local m = {}
        if type(t) == "table" then for k, v in pairs(t) do if type(k) == "string" then m[k] = v end end end
        return m
    end
    state.progress = as_map(state.progress)
    state.watched = as_map(state.watched)
    state.books = as_map(state.books)
    state.reader = as_map(state.reader)
end

local function save_state()
    local f = io.open(STATE_FILE .. ".tmp", "w")
    if not f then return end
    f:write(utils.format_json(state) or "{}")
    f:close()
    os.rename(STATE_FILE .. ".tmp", STATE_FILE)
end

load_state()

-- Приём файлов по Wi-Fi
local RECV_DIR = os.getenv("DECK_PLAYER_RECV") or (HOME .. "/Videos/Deck Player")
local R = { proc = nil, running = false, url = nil, host = nil, free = nil, current = nil, recent = {}, error = nil }

---------------------------------------------------------------------------
-- Типы файлов и цвета
---------------------------------------------------------------------------

local EXT = {}
for e in ("mkv mp4 m4v avi mov wmv flv webm ts m2ts mts mpg mpeg vob 3gp ogv rmvb rm divx asf f4v hevc h264 y4m"):gmatch("%S+") do EXT[e] = "video" end
for e in ("mp3 flac wav ogg oga opus m4a m4b aac wma alac ape wv aiff aif dsf dff mka ac3 dts mpc tta"):gmatch("%S+") do EXT[e] = "audio" end
for e in ("jpg jpeg png gif webp bmp tif tiff heic heif avif jxl"):gmatch("%S+") do EXT[e] = "image" end
for e in ("epub fb2"):gmatch("%S+") do EXT[e] = "book" end
EXT.txt_min = 8192 -- .txt меньше 8 КБ — скорее заметка, чем книга
-- Документы, которые читалка пока не открывает: показываем честно, с подсказкой
for e in ("pdf djvu djv mobi azw azw3 doc docx rtf odt cbz cbr"):gmatch("%S+") do EXT[e] = "doc" end

-- Тип по имени файла: kind, расширение, название без расширения.
-- Для .txt возвращает "txt": книга это или нет, решает размер.
local function name_kind(n)
    if lower(n):match("%.fb2%.zip$") then return "book", "fb2", n:sub(1, #n - 8) end
    local ext = n:match("%.([^%./]+)$")
    local lext = ext and ext:lower()
    local title = ext and n:sub(1, #n - #ext - 1) or n
    if lext == "txt" then return "txt", lext, title end -- книга, если не меньше EXT.txt_min
    return lext and EXT[lext] or "other", lext, title
end

local function kind_of(path)
    if not path then return "video" end
    local k = name_kind(basename(path))
    if k == "txt" then return "book" end
    return k == "other" and "video" or k
end

local C = {
    bg = "#0B0E13", row_sel = "#1A2431", text = "#F2F5FA", text2 = "#C3CCD8",
    muted = "#7D8797", faint = "#2A313C", dark = "#000000", white = "#FFFFFF",
    accent = o.accent, violet = "#7B5CFF",
    video = "#FF5C7A", audio = "#2FD39A", image = "#FFB547", dir = "#8C9BFF", book = "#E0A867", doc = "#9AA3B2",
    drive = o.accent, sd = "#FF9F43", home = "#A78BFA", wifi = "#22D3EE", other = "#8A93A3", ok = "#2FD39A",
}
local function kind_color(k) return C[k] or C.other end

local function ass_color(hex)
    hex = hex:gsub("#", "")
    return "&H" .. hex:sub(5, 6) .. hex:sub(3, 4) .. hex:sub(1, 2) .. "&"
end

---------------------------------------------------------------------------
-- ASS-рисование
---------------------------------------------------------------------------

local function f1(n) return string.format("%.1f", n) end

local function rrect(x, y, w, h, r)
    r = math.min(r or 0, w / 2, h / 2)
    local x2, y2 = x + w, y + h
    if r <= 0 then
        return string.format("m %s %s l %s %s l %s %s l %s %s", f1(x), f1(y), f1(x2), f1(y), f1(x2), f1(y2), f1(x), f1(y2))
    end
    local k = r * 0.5523
    return table.concat({
        "m", f1(x + r), f1(y),
        "l", f1(x2 - r), f1(y),
        "b", f1(x2 - r + k), f1(y), f1(x2), f1(y + r - k), f1(x2), f1(y + r),
        "l", f1(x2), f1(y2 - r),
        "b", f1(x2), f1(y2 - r + k), f1(x2 - r + k), f1(y2), f1(x2 - r), f1(y2),
        "l", f1(x + r), f1(y2),
        "b", f1(x + r - k), f1(y2), f1(x), f1(y2 - r + k), f1(x), f1(y2 - r),
        "l", f1(x), f1(y + r),
        "b", f1(x), f1(y + r - k), f1(x + r - k), f1(y), f1(x + r), f1(y),
    }, " ")
end

local function circle(cx, cy, r) return rrect(cx - r, cy - r, 2 * r, 2 * r, r) end

local function poly(pts)
    local t = { "m", f1(pts[1]), f1(pts[2]), "l" }
    for i = 3, #pts, 2 do t[#t + 1] = f1(pts[i]); t[#t + 1] = f1(pts[i + 1]) end
    return table.concat(t, " ")
end

local Ass = {}
Ass.__index = Ass
local function new_ass() return setmetatable({ ev = {} }, Ass) end

function Ass:shape(draw, color, alpha, extra)
    self.ev[#self.ev + 1] = string.format("{\\an7\\pos(0,0)\\bord0\\shad0\\1c%s\\1a&H%02X&%s\\p1}%s{\\p0}",
        ass_color(color), alpha or 0, extra or "", draw)
end

function Ass:text(x, y, s, size, color, op)
    op = op or {}
    local tags = string.format("\\an%d\\pos(%s,%s)\\fn%s\\fs%d\\b%d\\bord%s\\shad0\\1c%s\\1a&H%02X&\\3c&H000000&\\3a&H%02X&\\q2",
        op.an or 4, f1(x), f1(y), o.font, size, op.bold and 1 or 0, op.bord or 0,
        ass_color(color), op.alpha or 0, op.bord_alpha or 0x70)
    if op.sp then tags = tags .. "\\fsp" .. op.sp end
    if op.italic then tags = tags .. "\\i1" end
    if op.clip then
        tags = tags .. string.format("\\clip(%d,%d,%d,%d)", op.clip[1], op.clip[2], op.clip[3], op.clip[4])
    end
    self.ev[#self.ev + 1] = "{" .. tags .. (op.extra or "") .. "}" .. esc(s)
end

-- Иконки, нарисованные векторно (без зависимости от шрифтов)
local function icon(a, kind, cx, cy, s, color, alpha)
    alpha = alpha or 0
    if kind == "dir" then
        a:shape(rrect(cx - s * 0.5, cy - s * 0.4, s * 0.44, s * 0.24, s * 0.07), color, alpha)
        a:shape(rrect(cx - s * 0.5, cy - s * 0.27, s, s * 0.69, s * 0.09), color, alpha)
    elseif kind == "video" or kind == "play" then
        a:shape(poly({ cx - s * 0.28, cy - s * 0.38, cx + s * 0.4, cy, cx - s * 0.28, cy + s * 0.38 }), color, alpha)
    elseif kind == "audio" then
        a:shape(circle(cx - s * 0.14, cy + s * 0.24, s * 0.17), color, alpha)
        a:shape(rrect(cx - s * 0.02, cy - s * 0.42, s * 0.08, s * 0.68, s * 0.03), color, alpha)
        a:shape(poly({ cx + s * 0.02, cy - s * 0.42, cx + s * 0.38, cy - s * 0.28, cx + s * 0.38, cy - s * 0.1, cx + s * 0.02, cy - s * 0.24 }), color, alpha)
    elseif kind == "image" then
        a:shape(rrect(cx - s * 0.46, cy - s * 0.36, s * 0.92, s * 0.72, s * 0.1), color, math.max(alpha, 0xA8))
        a:shape(poly({ cx - s * 0.38, cy + s * 0.28, cx - s * 0.1, cy - s * 0.06, cx + s * 0.08, cy + s * 0.14,
            cx + s * 0.2, cy + s * 0.02, cx + s * 0.38, cy + s * 0.28 }), color, alpha)
        a:shape(circle(cx + s * 0.18, cy - s * 0.16, s * 0.08), color, alpha)
    elseif kind == "drive" then
        a:shape(rrect(cx - s * 0.13, cy - s * 0.48, s * 0.26, s * 0.26, s * 0.03), color, math.max(alpha, 0x70))
        a:shape(rrect(cx - s * 0.24, cy - s * 0.24, s * 0.48, s * 0.72, s * 0.09), color, alpha)
    elseif kind == "sd" then
        a:shape(poly({ cx - s * 0.3, cy - s * 0.45, cx + s * 0.1, cy - s * 0.45, cx + s * 0.3, cy - s * 0.25,
            cx + s * 0.3, cy + s * 0.45, cx - s * 0.3, cy + s * 0.45 }), color, alpha)
        for i = 0, 2 do
            a:shape(rrect(cx - s * 0.2 + i * s * 0.12, cy - s * 0.35, s * 0.06, s * 0.18, s * 0.02), C.bg, 0x40)
        end
    elseif kind == "home" then
        a:shape(rrect(cx - s * 0.5, cy - s * 0.24, s, s * 0.48, s * 0.22), color, alpha)
        a:shape(rrect(cx - s * 0.24, cy - s * 0.16, s * 0.48, s * 0.32, s * 0.04), C.bg, 0x30)
    elseif kind == "wifi" then
        local by = cy + s * 0.34
        local function arc(r1, r2)
            local pts, n = {}, 10
            local a1, a2 = -math.pi * 0.75, -math.pi * 0.25
            for i = 0, n do
                local t = a1 + (a2 - a1) * i / n
                pts[#pts + 1] = cx + math.cos(t) * r2; pts[#pts + 1] = by + math.sin(t) * r2
            end
            for i = n, 0, -1 do
                local t = a1 + (a2 - a1) * i / n
                pts[#pts + 1] = cx + math.cos(t) * r1; pts[#pts + 1] = by + math.sin(t) * r1
            end
            return poly(pts)
        end
        a:shape(circle(cx, by - s * 0.02, s * 0.09), color, alpha)
        a:shape(arc(s * 0.22, s * 0.34), color, alpha)
        a:shape(arc(s * 0.46, s * 0.58), color, alpha)
        a:shape(arc(s * 0.70, s * 0.82), color, alpha)
    elseif kind == "book" then
        a:shape(poly({ cx - s * 0.48, cy - s * 0.34, cx - s * 0.04, cy - s * 0.26, cx - s * 0.04, cy + s * 0.42,
            cx - s * 0.48, cy + s * 0.34 }), color, alpha)
        a:shape(poly({ cx + s * 0.04, cy - s * 0.26, cx + s * 0.48, cy - s * 0.34, cx + s * 0.48, cy + s * 0.34,
            cx + s * 0.04, cy + s * 0.42 }), color, math.max(alpha, 0x50))
    elseif kind == "check" then
        a:shape(poly({ cx - s * 0.4, cy, cx - s * 0.26, cy - s * 0.14, cx - s * 0.1, cy + s * 0.04,
            cx + s * 0.3, cy - s * 0.36, cx + s * 0.44, cy - s * 0.22, cx - s * 0.1, cy + s * 0.32 }), color, alpha)
    elseif kind == "pause" then
        a:shape(rrect(cx - s * 0.32, cy - s * 0.4, s * 0.22, s * 0.8, s * 0.05), color, alpha)
        a:shape(rrect(cx + s * 0.1, cy - s * 0.4, s * 0.22, s * 0.8, s * 0.05), color, alpha)
    elseif kind == "chevron_l" then
        a:shape(poly({ cx + s * 0.18, cy - s * 0.4, cx + s * 0.02, cy - s * 0.4, cx - s * 0.26, cy,
            cx + s * 0.02, cy + s * 0.4, cx + s * 0.18, cy + s * 0.4, cx - s * 0.1, cy }), color, alpha)
    elseif kind == "chevron" then
        a:shape(poly({ cx - s * 0.18, cy - s * 0.4, cx - s * 0.02, cy - s * 0.4, cx + s * 0.26, cy,
            cx - s * 0.02, cy + s * 0.4, cx - s * 0.18, cy + s * 0.4, cx + s * 0.1, cy }), color, alpha)
    else -- other
        a:shape(poly({ cx - s * 0.3, cy - s * 0.44, cx + s * 0.12, cy - s * 0.44, cx + s * 0.32, cy - s * 0.24,
            cx + s * 0.32, cy + s * 0.44, cx - s * 0.3, cy + s * 0.44 }), color, alpha)
    end
end

---------------------------------------------------------------------------
-- Экран и оверлей
---------------------------------------------------------------------------

local H = 800
local W = 1280
local SCALE = 1
local PX_W, PX_H = 1280, 800
local overlay = mp.create_osd_overlay("ass-events")
local hits = {}
local render -- forward
local render_pending = false

local function request_render()
    if render_pending then return end
    render_pending = true
    mp.add_timeout(0, function() render_pending = false; render() end)
end

mp.observe_property("osd-dimensions", "native", function(_, d)
    if d and d.w and d.h and d.w > 0 and d.h > 0 then
        SCALE = d.h / H
        PX_W, PX_H = d.w, d.h
        W = round(H * d.w / d.h)
        request_render()
    end
end)

pcall(mp.set_property, "background-color", C.bg)

-- IPC-сокет mpv: через него приходят нажатия геймпада и события приёма файлов
local function ensure_ipc()
    local sock = mp.get_property("input-ipc-server") or ""
    if sock == "" then
        sock = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/deck-player-" .. utils.getpid() .. ".sock"
        mp.set_property("input-ipc-server", sock)
    end
    return sock
end

local function add_hit(x1, y1, x2, y2, fn) hits[#hits + 1] = { x1, y1, x2, y2, fn } end

local function mouse_virtual()
    local m = mp.get_property_native("mouse-pos")
    if not m then return nil end
    return m.x / SCALE, m.y / SCALE
end

local function handle_hits()
    local x, y = mouse_virtual()
    if not x then return false end
    for i = #hits, 1, -1 do
        local h = hits[i]
        if x >= h[1] and x <= h[3] and y >= h[2] and y <= h[4] then h[5](x, y); return true end
    end
    return false
end

-- Тосты
local toast_msg, toast_until = nil, 0
local function toast(text, dur)
    toast_msg = text
    toast_until = now() + (dur or 2.2)
    request_render()
end

local function draw_toast(a, y)
    if not toast_msg or now() > toast_until then return end
    local fs = 20
    local tw = math.min(text_width(toast_msg, fs), W - 160)
    local w = tw + 48
    local x = (W - w) / 2
    a:shape(rrect(x, y - 22, w, 44, 22), C.dark, 0x30, "\\blur3")
    a:shape(rrect(x, y - 22, w, 44, 22), "#1C2430", 0x08)
    a:text(W / 2, y, fit(toast_msg, fs, W - 160), fs, C.text, { an = 5, bold = true })
end

-- Подсказки кнопок
local function draw_button(a, x, y, btn)
    if btn == "A" or btn == "B" or btn == "X" or btn == "Y" then
        a:shape(circle(x + 13, y, 13), C.text, 0)
        a:text(x + 13, y + 1, btn, 16, C.bg, { an = 5, bold = true })
        return 26
    elseif btn == "LR" or btn == "UD" then
        a:shape(rrect(x, y - 13, 38, 26, 8), C.text, 0)
        if btn == "LR" then
            a:shape(poly({ x + 7, y, x + 15, y - 6, x + 15, y + 6 }), C.bg, 0)
            a:shape(poly({ x + 31, y, x + 23, y - 6, x + 23, y + 6 }), C.bg, 0)
        else
            a:shape(poly({ x + 19, y - 9, x + 13, y - 2, x + 25, y - 2 }), C.bg, 0)
            a:shape(poly({ x + 19, y + 9, x + 13, y + 2, x + 25, y + 2 }), C.bg, 0)
        end
        return 38
    elseif btn == "VIEW" then
        a:shape(rrect(x, y - 13, 34, 26, 13), C.text, 0)
        a:shape(rrect(x + 9, y - 6, 10, 8, 2), C.bg, 0)
        a:shape(rrect(x + 15, y - 2, 10, 8, 2), C.bg, 0)
        return 34
    elseif btn == "MENU" then
        a:shape(rrect(x, y - 13, 34, 26, 13), C.text, 0)
        for i = -1, 1 do a:shape(rrect(x + 10, y - 1 + i * 5, 14, 2.4, 1), C.bg, 0) end
        return 34
    else
        local tw = text_width(btn, 14) + 16
        a:shape(rrect(x, y - 12, tw, 24, 7), C.text, 0)
        a:text(x + tw / 2, y + 1, btn, 14, C.bg, { an = 5, bold = true })
        return tw
    end
end

local function draw_hints(a, x, y, list)
    for _, h in ipairs(list) do
        local bw = draw_button(a, x, y, h[1])
        if h[2] == "" then
            x = x + bw + 6
        else
            a:text(x + bw + 8, y, h[2], 18, C.text2)
            local total = bw + 8 + text_width(h[2], 18)
            if h[3] then add_hit(x - 6, y - 22, x + total + 6, y + 22, h[3]) end
            x = x + total + 26
        end
    end
    return x
end

-- Фон: тёмная база и мягкие пятна света в цвет выбранного файла
local function draw_bg(a, tint)
    a:shape(rrect(0, 0, W, H, 0), C.bg, 0)
    if tint ~= false then
        tint = tint or C.accent
        a:shape(circle(W * 0.06, -30, 430), tint, 0xC4, "\\blur120")
        a:shape(circle(W * 0.5, -200, 320), tint, 0xE2, "\\blur120")
        a:shape(circle(W * 0.98, H + 80, 360), C.violet, 0xD8, "\\blur110")
    end
end

-- Батарея (Steam Deck: BAT1)
local battery_cache, battery_time = nil, -100
local function battery()
    if now() - battery_time < 30 then return battery_cache end
    battery_time = now()
    battery_cache = nil
    for _, b in ipairs({ "BAT1", "BAT0" }) do
        local f = io.open("/sys/class/power_supply/" .. b .. "/capacity", "r")
        if f then
            local cap = tonumber(f:read("*l") or "")
            f:close()
            local st = io.open("/sys/class/power_supply/" .. b .. "/status", "r")
            local status = st and st:read("*l") or ""
            if st then st:close() end
            if cap then battery_cache = { cap = cap, charging = status == "Charging" or status == "Full" } end
            break
        end
    end
    return battery_cache
end

local function draw_status(a, y)
    a:text(W - 48, y, os.date("%H:%M"), 28, C.text, { an = 6, bold = true })
    local b = battery()
    if b then
        local label = b.cap .. "%"
        local tx = W - 48 - text_width(label, 16)
        a:text(W - 48, y + 28, label, 16, C.muted, { an = 6, bold = true })
        local bx, by = tx - 34, y + 28
        a:shape(rrect(bx, by - 7, 24, 14, 3.5), C.muted, 0x90)
        local col = b.charging and C.ok or (b.cap <= 15 and C.video or C.text2)
        a:shape(rrect(bx + 2, by - 5, 20 * b.cap / 100, 10, 2), col, 0)
        a:shape(rrect(bx + 24.5, by - 3, 2.5, 6, 1), C.muted, 0x90)
    end
end

---------------------------------------------------------------------------
-- Миниатюры: отдельный процесс mpv рендерит кадр в raw BGRA с готовой
-- альфой (скруглённые углы, мягко тающий фон-заставка) и заодно печатает
-- длительность, разрешение и теги. overlay-add выводит картинку поверх OSD.
---------------------------------------------------------------------------

local thumbs = { status = {}, queue = {}, running = 0, want = {}, shown = {}, meta = {}, color = {},
    plain = false, ready = false }
local MAX_SLOTS = 40
local mode = "browser"
local dir_cache = {}

local function file_size(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local sz = f:seek("end")
    f:close()
    return sz
end

local function thumb_status(file, need)
    local st = thumbs.status[file]
    if st then return st end
    local sz = file_size(file)
    if sz and sz >= need then st = "ready"
    elseif file_size(file .. ".fail") then st = "fail" end
    thumbs.status[file] = st
    return st
end

local function src_key(src) return hash(src.path .. "|" .. tostring(src.size) .. "|" .. tostring(src.mtime)) end

-- Альфа скруглённого прямоугольника для geq (запятые экранированы для lavfi)
local function rounded_alpha(r)
    return string.format("clip((%d-hypot(max(max(%d-X\\,X-(W-1-%d))\\,0)\\,max(max(%d-Y\\,Y-(H-1-%d))\\,0))+0.5)*255\\,0\\,255)",
        r, r, r, r, r)
end
-- Фон-заставка: прозрачная слева и снизу, проявляется к правому краю экрана
local HERO_ALPHA = "255*pow(min(1\\,X/(W*0.55))\\,1.4)*min(1\\,(H-1-Y)/(H*0.4))*min(1\\,Y/(H*0.1))"

-- overlay-add ждёт BGRA с premultiplied alpha
local function premul_vf(A, dim)
    local m = dim and string.format("*%.2f", dim) or ""
    local function ch(c) return string.format("%s='%s(X\\,Y)*(%s)/255%s'", c, c, A, m) end
    return string.format("format=rgba,geq=%s:%s:%s:a='%s',format=bgra", ch("r"), ch("g"), ch("b"), A)
end

local META_MSG = "DPMETA\t${=duration:}\t${width:}\t${height:}\t${video-format:}\t${metadata/by-key/artist:}\t${metadata/by-key/album:}\t${metadata/by-key/title:}"

local function parse_meta(text)
    local line = text and text:match("DPMETA\t[^\r\n]*")
    if not line then return nil end
    local f = {}
    for v in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = v end
    local function s(v) return (v and v ~= "") and v or nil end
    return { line = line, dur = tonumber(f[2]), w = tonumber(f[3]), h = tonumber(f[4]), vcodec = s(f[5]),
        artist = s(f[6]), album = s(f[7]), title = s(f[8]) }
end

local function get_meta(src)
    if not src or not src.path then return nil end
    local k = src_key(src)
    local m = thumbs.meta[k]
    if m == nil then
        local f = io.open(THUMB_DIR .. "/" .. k .. ".meta", "r")
        m = f and parse_meta(f:read("*a")) or false
        if f then f:close() end
        thumbs.meta[k] = m
    end
    return m or nil
end

-- Книги: название, автор, обложка (их достаёт deck-book.py, результат лежит рядом с миниатюрами)
local Book = { info = {} }

function Book.base(mkey) return THUMB_DIR .. "/" .. mkey .. ".book" end

function Book.get(src)
    if not src or not src.path then return nil end
    local k = src_key(src)
    local i = Book.info[k]
    if i == nil then
        local f = io.open(Book.base(k) .. ".json", "r")
        i = f and utils.parse_json(f:read("*a") or "") or false
        if f then f:close() end
        if type(i) ~= "table" then i = false end
        Book.info[k] = i
    end
    return i or nil
end

-- Разбивка текста на строки по ширине (не больше n строк, последняя с многоточием)
function Book.wrap(s, fs, maxw, n)
    local lines, line = {}, ""
    for word in tostring(s or ""):gmatch("%S+") do
        local cand = line == "" and word or (line .. " " .. word)
        if line ~= "" and text_width(cand, fs) > maxw then
            lines[#lines + 1] = line
            line = word
        else
            line = cand
        end
    end
    if line ~= "" then lines[#lines + 1] = line end
    if n and #lines > n then
        local last = table.concat(lines, " ", n)
        for i = #lines, n, -1 do lines[i] = nil end
        lines[n] = fit(last .. " …", fs, maxw)
    end
    for i, l in ipairs(lines) do lines[i] = fit(l, fs, maxw) end
    return lines
end

-- Обложка-заглушка для книг без картинки (TXT, FB2 без coverpage)
Book.PAL = { "#7A2E3A", "#24506E", "#35603F", "#6E4A26", "#46397A", "#6B2E5C", "#2A6464" }
function Book.gen_cover(a, x, y, w, h, title, author)
    title = title or ""
    local col = Book.PAL[(tonumber(hash(title):match("^%d+")) or 0) % #Book.PAL + 1]
    local d = rrect(x, y, w, h, math.max(3, w * 0.035))
    a:shape(rrect(x + w * 0.04, y + h * 0.03, w, h, math.max(3, w * 0.035)), C.dark, 0x60, "\\blur" .. round(w * 0.06))
    a:shape(d, col, 0)
    a:shape(circle(x + w * 0.9, y + h * 0.05, w * 0.8), C.white, 0xE0, "\\blur" .. round(w * 0.3) .. "\\clip(" .. d .. ")")
    a:shape(rrect(x, y, w * 0.06, h, 0), C.dark, 0xA0, "\\clip(" .. d .. ")")
    local gold = "#E9D5A6"
    a:shape(rrect(x + w * 0.16, y + h * 0.16, w * 0.7, math.max(1, h * 0.006), 0), gold, 0x50)
    a:shape(rrect(x + w * 0.16, y + h * 0.7, w * 0.7, math.max(1, h * 0.006), 0), gold, 0x50)
    local fs = clamp(round(w * 0.105), 6, 34)
    for word in title:gmatch("%S+") do -- длинное слово не режем, а уменьшаем шрифт
        local ww = text_width(word, 1) * 1.08
        if ww * fs > w * 0.76 then fs = math.max(5, math.floor(w * 0.76 / ww)) end
    end
    local lines = Book.wrap(title, fs, w * 0.74, 4)
    local ty = y + h * 0.43 - (#lines - 1) * fs * 0.6
    for _, l in ipairs(lines) do
        a:text(x + w * 0.53, ty, l, fs, "#F6EEDC", { an = 5, bold = true })
        ty = ty + fs * 1.2
    end
    if author and author ~= "" then
        local afs = math.max(5, round(fs * 0.68))
        a:text(x + w * 0.53, y + h * 0.8, fit(author, afs, w * 0.76), afs, gold, { an = 5, alpha = 0x20 })
    end
end

local function job_vf(job)
    local base = string.format("scale=%d:%d:force_original_aspect_ratio=increase:flags=bicubic,crop=%d:%d,setsar=1",
        job.w, job.h, job.w, job.h)
    if job.fit and job.w > job.h then
        -- обложка книги в широкой карточке: целиком по центру, по бокам — она же, размытая
        local function ev(n) return math.max(2, math.floor(n / 2) * 2) end
        local m = round(job.h * 0.09)
        local qw, qh = ev(job.w / 4), ev(job.h / 4)
        base = string.format("format=rgb24,split=2[bg][fg];[bg]scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d,"
            .. "setsar=1,boxblur=lr=5:lp=2,scale=%d:%d,eq=brightness=-0.2:saturation=1.2[b];"
            .. "[fg]scale=%d:%d:force_original_aspect_ratio=decrease:flags=bicubic,setsar=1[f];[b][f]overlay=(W-w)/2:(H-h)/2",
            qw, qh, qw, qh, job.w, job.h, job.w - 2 * m, job.h - 2 * m)
    end
    if thumbs.plain or job.style == "plain" then return "lavfi=[" .. base .. ",format=bgra]" end
    local r = tonumber(job.style:match("^card(%d+)$"))
    if r then return "lavfi=[" .. base .. "," .. premul_vf(rounded_alpha(math.max(1, round(r * SCALE)))) .. "]" end
    return "lavfi=[" .. base .. "," .. premul_vf(HERO_ALPHA, 0.88) .. "]"
end

local run_thumb_jobs
do
local function thumb_done(job, ok, tmp)
    if ok then
        os.rename(tmp, job.file)
        thumbs.status[job.file] = "ready"
    else
        if tmp then os.remove(tmp) end
        local mk = io.open(job.file .. ".fail", "w")
        if mk then mk:close() end
        thumbs.status[job.file] = "fail"
    end
end

local function thumb_launch(job)
    local tmp = job.file .. ".tmp"
    local args = { o.mpv_bin, "--no-config", "--msg-level=all=no,term-msg=info", "--no-audio", "--no-sub",
        "--hwdec=no", "--frames=1", "--vf=" .. job_vf(job), "--ovc=rawvideo", "--of=rawvideo", "--o=" .. tmp,
        "--term-playing-msg=" .. META_MSG }
    if job.kind == "video" then args[#args + 1] = "--start=20%" end
    args[#args + 1] = "--"
    args[#args + 1] = job.path
    mp.command_native_async({ name = "subprocess", args = args, playback_only = false,
        capture_stdout = true, capture_stderr = true }, function(_, res)
        thumbs.running = thumbs.running - 1
        local m = (not job.fit) and res and parse_meta((res.stdout or "") .. "\n" .. (res.stderr or ""))
        if m and not thumbs.meta[job.mkey] then
            thumbs.meta[job.mkey] = m
            local f = io.open(THUMB_DIR .. "/" .. job.mkey .. ".meta", "w")
            if f then f:write(m.line, "\n"); f:close() end
        end
        local sz = file_size(tmp)
        thumb_done(job, sz and sz >= job.w * job.h * 4, tmp)
        request_render()
        run_thumb_jobs()
    end)
end

-- Книга: сначала deck-book.py достаёт обложку, потом она идёт в обычный конвейер миниатюр
local function book_launch(job)
    local info = Book.get(job)
    if info then
        if info.cover and utils.file_info(info.cover) then
            job.path, job.fit = info.cover, true
            thumb_launch(job)
        else
            thumbs.running = thumbs.running - 1
            thumb_done(job, false)
            request_render()
            run_thumb_jobs()
        end
        return
    end
    local script = mp.command_native({ "expand-path", "~~/bin/deck-book.py" })
    mp.command_native_async({ name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = true,
        args = { o.python, script, "cover", job.path, Book.base(job.mkey) } }, function()
        Book.info[job.mkey] = nil
        if not Book.get(job) then Book.info[job.mkey] = { title = job.title } end
        book_launch(job)
    end)
end

run_thumb_jobs = function()
    if not thumbs.ready then return end
    while thumbs.running < o.thumb_workers and #thumbs.queue > 0 do
        local job = table.remove(thumbs.queue, 1)
        if not thumbs.status[job.file] then
            thumbs.status[job.file] = "pending"
            thumbs.running = thumbs.running + 1
            if job.kind == "book" then book_launch(job) else thumb_launch(job) end
        end
    end
end
end -- конвейер миниатюр

-- Проверка, что в сборке ffmpeg есть geq; иначе миниатюры будут без скруглений
local function probe_thumbs()
    if not o.thumbnails then thumbs.ready = true; return end
    local tmp = THUMB_DIR .. "/probe.tmp"
    mp.command_native_async({ name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = true,
        args = { o.mpv_bin, "--no-config", "--msg-level=all=no", "--frames=1",
            "--vf=lavfi=[" .. premul_vf(rounded_alpha(6)) .. "]", "--ovc=rawvideo", "--of=rawvideo", "--o=" .. tmp,
            "av://lavfi:color=c=red:s=32x32:d=1" } }, function()
        local ok = (file_size(tmp) or 0) >= 32 * 32 * 4
        os.remove(tmp)
        if not ok then
            thumbs.plain = true
            msg.warn("в ffmpeg нет geq: миниатюры без скруглений")
        end
        thumbs.ready = true
        request_render()
    end)
end

-- style: "card<радиус>" — карточка со скруглением, "hero" — фон-заставка, "plain" — как есть
local function thumb_file(src, w, h, style, queue, front)
    if not o.thumbnails or not src or not src.path then return nil end
    local pw, ph = round(w * SCALE), round(h * SCALE)
    local file = string.format("%s/%s_%dx%d_%s.bgra", THUMB_DIR, src_key(src), pw, ph, style)
    local st = thumb_status(file, pw * ph * 4)
    if st == nil and queue ~= false then
        local job = { file = file, path = src.path, kind = src.kind, w = pw, h = ph, style = style, mkey = src_key(src),
            size = src.size, mtime = src.mtime, title = src.title }
        if front then table.insert(thumbs.queue, 1, job) else thumbs.queue[#thumbs.queue + 1] = job end
    end
    return file, st, pw, ph
end

local function thumb_show(slot, file, x, y, pw, ph)
    if slot > MAX_SLOTS then return end
    thumbs.want[slot] = { file = file, x = round(x * SCALE), y = round(y * SCALE), w = pw, h = ph }
end

-- Средний цвет картинки (для цветной подсветки фона под выбранный файл)
local function thumb_color(file, pw, ph)
    local c = thumbs.color[file]
    if c ~= nil then return c or nil end
    local f = io.open(file, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    local rs, gs, bs, n = 0, 0, 0, 0
    for yy = 1, 6 do
        for xx = 1, 8 do
            local i = (math.floor(ph * yy / 7) * pw + math.floor(pw * xx / 9)) * 4 + 1
            local b, g, r = data:byte(i, i + 2)
            if r then rs, gs, bs, n = rs + r, gs + g, bs + b, n + 1 end
        end
    end
    c = false
    if n > 0 then
        local r, g, b = rs / n, gs / n, bs / n
        if math.max(r, g, b) - math.min(r, g, b) > 14 then
            local gray = (r + g + b) / 3
            r, g, b = gray + (r - gray) * 1.9, gray + (g - gray) * 1.9, gray + (b - gray) * 1.9
            local mx = math.max(r, g, b, 1)
            local k = 235 / mx
            c = string.format("#%02X%02X%02X", clamp(round(r * k), 0, 255), clamp(round(g * k), 0, 255),
                clamp(round(b * k), 0, 255))
        end
    end
    thumbs.color[file] = c
    return c or nil
end

local function thumbs_commit()
    for slot = 1, MAX_SLOTS do
        local w, cur = thumbs.want[slot], thumbs.shown[slot]
        if w then
            local key = w.file .. "@" .. w.x .. "," .. w.y
            if cur ~= key then
                mp.command_native({ "overlay-add", tostring(slot), tostring(w.x), tostring(w.y), w.file, "0",
                    "bgra", tostring(w.w), tostring(w.h), tostring(w.w * 4) })
                thumbs.shown[slot] = key
            end
        elseif cur then
            mp.command_native({ "overlay-remove", tostring(slot) })
            thumbs.shown[slot] = nil
        end
    end
    run_thumb_jobs()
end

---------------------------------------------------------------------------
-- Файловый браузер
---------------------------------------------------------------------------

local B = { path = nil, items = {}, cursor = 1, top = 1, stack = {}, root = nil, error = nil, quit_until = 0, center = false }
local SORTS = { "Имя", "Дата", "Размер" }
-- Картинки-обложки папки: в сетке их не показываем, если рядом есть видео или музыка
local COVER_NAMES = { poster = true, cover = true, folder = true, fanart = true, backdrop = true, front = true }
local SKIP = { ["System Volume Information"] = true, ["$RECYCLE.BIN"] = true, ["$Recycle.Bin"] = true, ["lost+found"] = true }

local function scan_dir(path)
    local dirs, err = utils.readdir(path, "dirs")
    if not dirs then return nil, err end
    local files = utils.readdir(path, "files") or {}
    local items = {}
    for _, n in ipairs(dirs) do
        if n:sub(1, 1) ~= "." and not SKIP[n] then
            local p = join(path, n)
            local fi = utils.file_info(p)
            items[#items + 1] = { name = n, title = n, path = p, kind = "dir", is_dir = true,
                mtime = fi and fi.mtime, key = sort_key(n) }
        end
    end
    for _, n in ipairs(files) do
        if n:sub(1, 1) ~= "." then
            local kind, lext, title = name_kind(n)
            local p, fi = join(path, n), nil
            if kind == "txt" then
                fi = utils.file_info(p)
                kind = (fi and fi.size or 0) >= EXT.txt_min and "book" or "other"
            end
            if kind ~= "other" or state.show_all then
                fi = fi or utils.file_info(p)
                items[#items + 1] = { name = n, title = title, ext = lext,
                    path = p, kind = kind, size = fi and fi.size, mtime = fi and fi.mtime, key = sort_key(n) }
            end
        end
    end
    local has_av = false
    for _, it in ipairs(items) do
        if it.kind == "video" or it.kind == "audio" or it.kind == "book" then has_av = true; break end
    end
    if has_av and not state.show_all then
        local kept = {}
        for _, it in ipairs(items) do
            if not (it.kind == "image" and COVER_NAMES[lower(it.title)]) then kept[#kept + 1] = it end
        end
        items = kept
    end
    table.sort(items, function(a, b)
        if a.is_dir ~= b.is_dir then return a.is_dir == true end
        if state.sort == 2 and (a.mtime or 0) ~= (b.mtime or 0) then return (a.mtime or 0) > (b.mtime or 0) end
        if state.sort == 3 and (a.size or 0) ~= (b.size or 0) then return (a.size or 0) > (b.size or 0) end
        return a.key < b.key
    end)
    return items
end

local function read_mounts()
    local f = io.open("/proc/mounts", "r")
    if not f then return nil end
    local m = {}
    for line in f:lines() do
        local dev, mnt = line:match("^(%S+)%s+(%S+)")
        if mnt then
            mnt = mnt:gsub("\\(%d%d%d)", function(oc) return string.char(tonumber(oc, 8)) end)
            m[mnt] = dev
        end
    end
    f:close()
    return m
end

local HOME_DIRS = {
    { "Videos", "Видео", "video" }, { "Music", "Музыка", "audio" }, { "Pictures", "Изображения", "image" },
    { "Downloads", "Загрузки", "dir" },
}

-- «Продолжить просмотр»: недосмотренные файлы, которые сейчас доступны
local MAX_CONT = 5
local function continue_items()
    local list = {}
    for p, pr in pairs(state.progress) do
        if type(pr) == "table" and pr.pos then list[#list + 1] = { p, pr.t or 0 } end
    end
    for p, bk in pairs(state.books) do
        if type(bk) == "table" and bk.pct and bk.pct > 0 and not bk.done then list[#list + 1] = { p, bk.t or 0 } end
    end
    table.sort(list, function(x, y) if x[2] ~= y[2] then return x[2] > y[2] end return x[1] < y[1] end)
    local items = {}
    for _, e in ipairs(list) do
        if #items >= MAX_CONT then break end
        local fi = utils.file_info(e[1])
        if fi and fi.is_file then
            local n = basename(e[1])
            local _, ext, title = name_kind(n)
            items[#items + 1] = { title = title, name = n, ext = ext,
                path = e[1], kind = kind_of(e[1]), size = fi.size, mtime = fi.mtime, cont = true, key = "" }
        end
    end
    return items
end

local function find_home_items()
    local items, seen = continue_items(), {}
    local mounts = read_mounts()
    local user = os.getenv("USER") or "deck"
    local function add_drive(p, kind, sub)
        if seen[p] then return end
        seen[p] = true
        local dev = mounts and mounts[p] or ""
        if not kind then
            kind, sub = "drive", "Внешний накопитель"
            if dev:match("mmcblk") or basename(p):match("^mmcblk") then kind, sub = "sd", "Карта microSD"
            elseif dev:match("^/dev/sd") then sub = "USB-накопитель" end
        end
        items[#items + 1] = { title = basename(p), name = basename(p), path = p, kind = kind, is_dir = true,
            sub = sub, root = true, drive = kind ~= "home", key = sort_key(basename(p)) }
    end
    for _, base in ipairs({ "/run/media", "/media" }) do
        local ds = utils.readdir(base, "dirs")
        if ds then
            table.sort(ds)
            for _, n in ipairs(ds) do
                local p = join(base, n)
                if n == user or n == "deck" then
                    local subs = utils.readdir(p, "dirs")
                    if subs then
                        table.sort(subs)
                        for _, s in ipairs(subs) do add_drive(join(p, s)) end
                    end
                elseif n:sub(1, 1) ~= "." then
                    add_drive(p)
                end
            end
        end
    end
    for r in (o.roots or ""):gmatch("[^;]+") do
        r = r:gsub("^%s+", ""):gsub("%s+$", "")
        if r ~= "" and utils.file_info(r) then add_drive(r, "drive", "Папка · " .. (HOME ~= "" and starts_with(r, HOME .. "/") and ("~" .. r:sub(#HOME + 1)) or r)) end
    end
    local rfi = utils.file_info(RECV_DIR)
    if rfi and rfi.is_dir then
        add_drive(RECV_DIR, "home", "Steam Deck · ~/Videos/Deck Player")
        items[#items].title = "Принятые по Wi-Fi"
        items[#items].kind = "wifi"
        items[#items].drive = false
    end
    for _, hd in ipairs(HOME_DIRS) do
        local p = join(HOME, hd[1])
        local fi = utils.file_info(p)
        if fi and fi.is_dir and utils.readdir(p) then
            local n = #items
            add_drive(p, "home", "Steam Deck · ~/" .. hd[1])
            if #items > n then items[#items].title = hd[2]; items[#items].icon = hd[3] end
        end
    end
    items[#items + 1] = { title = "Приём по Wi-Fi", name = "wifi", path = "wifi:", kind = "wifi",
        wifi = true, key = "~wifi" }
    return items
end

local function drives_signature(items)
    local t = {}
    for _, it in ipairs(items) do t[#t + 1] = it.path end
    return table.concat(t, "\n")
end

local function load_items()
    B.error = nil
    dir_cache = {}
    if B.path == nil then
        B.items = find_home_items()
    else
        local items, err = scan_dir(B.path)
        if not items then B.items = {}; B.error = err or "нет доступа"
        else B.items = items end
    end
    B.cursor = clamp(B.cursor, 1, math.max(1, #B.items))
end

local function focus_path(p)
    if not p then return false end
    for i, it in ipairs(B.items) do
        if it.path == p then B.cursor = i; B.center = true; return true end
    end
    return false
end

local function open_dir(it)
    if B.quit_until > now() then B.quit_until = 0; toast_until = 0 end
    B.stack[#B.stack + 1] = { path = B.path, focus = it.path, root = B.root }
    if it.root then B.root = { label = it.title, path = it.path, sub = it.sub } end
    B.path = it.path
    B.cursor, B.top = 1, 1
    load_items()
    state.last_dir = B.path
    request_render()
end

local function go_back()
    local fr = table.remove(B.stack)
    if not fr then return false end
    B.path, B.root = fr.path, fr.root
    B.cursor, B.top = 1, 1
    load_items()
    focus_path(fr.focus)
    state.last_dir = B.path
    request_render()
    return true
end

local function go_home(message)
    B.stack, B.path, B.root, B.cursor, B.top = {}, nil, nil, 1, 1
    load_items()
    if message then toast(message, 3) end
    request_render()
end

local function restore_location(dir)
    if not dir or not utils.file_info(dir) then return end
    for _, it in ipairs(B.items) do
        if dir == it.path or starts_with(dir, it.path .. "/") then
            focus_path(it.path)
            open_dir(it)
            local p = it.path
            for part in dir:sub(#it.path + 2):gmatch("[^/]+") do
                local np = join(p, part)
                open_dir({ path = np, title = part })
                p = np
            end
            return
        end
    end
end

---------------------------------------------------------------------------
-- Воспроизведение
---------------------------------------------------------------------------

local cur = { path = nil, kind = nil, pos = nil, dur = nil, loading = false, resumed = nil, has_cover = false }
local pending_load = false
local osd_until = 0
local info_open = false
local slideshow_timer = nil
local vol_until = 0
local seek_fx = { total = 0, t = -10 }
local upnext_left -- ниже, в рендере плеера

local src_cache = {}
local function file_src(p)
    if not p then return nil end
    local s = src_cache[p]
    if s == nil then
        local fi = utils.file_info(p)
        s = fi and { path = p, kind = kind_of(p), size = fi.size, mtime = fi.mtime } or false
        src_cache[p] = s
    end
    return s or nil
end

local function even(n) return math.max(2, math.floor(n / 2) * 2) end

-- Обложка на экране музыки (в координатах интерфейса)
local function art_rect()
    local S = round(H * 0.56)
    return round(W * 0.075), round((H - S) / 2 - 36), S
end

-- Музыка: размытая обложка во весь экран + чёткая обложка со скруглением слева
local function art_vf()
    local pw, ph = even(PX_W), even(PX_H)
    local ax, ay, S = art_rect()
    local s = even(S * SCALE)
    local fg = string.format("scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d,setsar=1", s, s, s, s)
    if not thumbs.plain then
        fg = fg .. string.format(",format=rgba,geq=r='r(X\\,Y)':g='g(X\\,Y)':b='b(X\\,Y)':a='%s'", rounded_alpha(round(24 * SCALE)))
    end
    local qw, qh = even(pw / 4), even(ph / 4)
    return string.format("lavfi=[split=2[bg][fg];[bg]scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d,setsar=1,"
        .. "boxblur=lr=12:lp=3,scale=%d:%d,eq=brightness=-0.34:saturation=1.25[b];[fg]%s[f];[b][f]overlay=%d:%d]",
        qw, qh, qw, qh, pw, ph, fg, round(ax * SCALE), round(ay * SCALE))
end

-- Фото: вместо чёрных полей — то же фото, размытое и затемнённое
local function photo_vf()
    local pw, ph = even(PX_W * 2), even(PX_H * 2)
    local qw, qh = even(PX_W / 4), even(PX_H / 4)
    return string.format("lavfi=[split=2[bg][fg];[bg]scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d,setsar=1,"
        .. "boxblur=lr=10:lp=3,scale=%d:%d,eq=brightness=-0.22:saturation=1.2[b];"
        .. "[fg]scale=%d:%d:force_original_aspect_ratio=decrease,setsar=1[f];[b][f]overlay=(W-w)/2:(H-h)/2]",
        qw, qh, qw, qh, pw, ph, pw, ph)
end
local set_bindings, browser_bindings, player_bindings -- forward

local function stop_slideshow()
    if slideshow_timer then slideshow_timer:kill(); slideshow_timer = nil end
end

local function thumbs_clear()
    thumbs.want = {}
    thumbs.queue = {}
    thumbs_commit()
end

local function enter_browser(focus)
    mode = "browser"
    info_open = false
    stop_slideshow()
    set_bindings(browser_bindings())
    load_items()
    if focus then focus_path(focus) end
    request_render()
end

local function start_playback(paths, idx, kind)
    if #paths == 0 then return end
    pending_load = true
    mode = "player"
    cur.kind, cur.loading = kind, true
    osd_until = now() + 3
    thumbs_clear()
    set_bindings(player_bindings())
    mp.commandv("loadfile", paths[idx], "replace")
    local count = 1
    for i = idx + 1, #paths do mp.commandv("loadfile", paths[i], "append"); count = count + 1 end
    for i = 1, idx - 1 do
        mp.commandv("loadfile", paths[i], "append")
        mp.commandv("playlist-move", tostring(count), tostring(i - 1))
        count = count + 1
    end
    request_render()
end

local function first_media_kind()
    for _, k in ipairs({ "video", "audio", "image" }) do
        for _, x in ipairs(B.items) do if x.kind == k then return k end end
    end
end

local function play_folder(from_cursor)
    local it = B.items[B.cursor]
    local kind = it and it.kind
    if not from_cursor or not (kind == "video" or kind == "audio" or kind == "image") then
        kind = first_media_kind()
        from_cursor = false
    end
    if not kind then toast("В этой папке нечего воспроизводить"); return end
    local paths, start = {}, 1
    for _, x in ipairs(B.items) do
        if x.kind == kind then
            paths[#paths + 1] = x.path
            if from_cursor and x == it then start = #paths end
        end
    end
    start_playback(paths, start, kind)
end

local open_wifi -- объявлено ниже

-- Запуск файла вместе с соседями по папке (для «Продолжить просмотр»)
local function play_in_folder(path)
    local dir = path:match("^(.*)/[^/]+$")
    local kind = kind_of(path)
    local paths, start = {}, 1
    for _, x in ipairs(dir and scan_dir(dir) or {}) do
        if x.kind == kind then
            paths[#paths + 1] = x.path
            if x.path == path then start = #paths end
        end
    end
    if #paths == 0 then paths = { path } end
    start_playback(paths, start, kind)
end

local function activate()
    local it = B.items[B.cursor]
    if not it then return end
    if it.wifi then open_wifi()
    elseif it.kind == "book" then Book.open(it.path)
    elseif it.kind == "doc" then
        toast("Формат " .. upper(it.ext or "") .. " пока не открывается. Читаются EPUB, FB2 и TXT", 3.5)
    elseif it.cont then play_in_folder(it.path)
    elseif it.is_dir then open_dir(it)
    elseif it.kind == "other" then start_playback({ it.path }, 1, "video")
    else play_folder(true) end
end

local function record_progress(path, kind, pos, dur, eof)
    if not path or not (kind == "video" or kind == "audio") then return end
    local long = kind == "video" or (dur and dur > 600)
    if not long then return end
    local near_end = eof or (dur and pos and dur > 0 and (dur - pos) < math.max(20, dur * 0.03))
    if near_end then
        state.watched[path] = true
        state.progress[path] = nil
    elseif pos and pos > 15 then
        state.progress[path] = { pos = math.floor(pos), dur = dur and math.floor(dur), t = os.time() }
    end
    save_state()
end

mp.add_hook("on_load", 50, function()
    local p = mp.get_property("path")
    local r = p and state.progress[p]
    cur.resumed = nil
    if r and r.pos and r.pos > 5 then
        mp.set_property("file-local-options/start", tostring(r.pos))
        cur.resumed = r.pos
    end
    local k = p and kind_of(p)
    if k == "audio" then
        mp.set_property("file-local-options/vf", art_vf())
    elseif k == "image" and not p:lower():match("%.gif$") then
        mp.set_property("file-local-options/vf", photo_vf())
    end
end)

mp.register_event("start-file", function()
    pending_load = false
    cur.path = mp.get_property("path")
    cur.kind = kind_of(cur.path)
    cur.pos, cur.dur, cur.loading, cur.has_cover = nil, nil, true, false
    cur.src = file_src(cur.path)
    mp.set_property_number("video-zoom", 0)
    mp.set_property_number("video-pan-x", 0)
    mp.set_property_number("video-pan-y", 0)
    request_render()
end)

mp.register_event("file-loaded", function()
    cur.loading = false
    cur.has_cover = mp.get_property_native("current-tracks/video") ~= nil
    if cur.path and cur.path:lower():match("%.gif$") then
        mp.set_property("file-local-options/loop-file", "inf")
    end
    if cur.resumed then toast("Продолжаем с " .. fmt_time(cur.resumed) .. "   ·   L3 — с начала", 3.5) end
    osd_until = now() + 3
    request_render()
end)

mp.register_event("end-file", function(e)
    if cur.path then
        record_progress(cur.path, cur.kind, cur.pos, cur.dur, e.reason == "eof")
        if e.reason == "error" then toast("Не удалось воспроизвести: " .. basename(cur.path), 3.5) end
    end
    state.last_played = cur.path or state.last_played
    cur.path = nil
    if mode == "browser" then request_render() end
end)

mp.observe_property("time-pos", "number", function(_, v) if v then cur.pos = v end end)
mp.observe_property("duration", "number", function(_, v) if v then cur.dur = v end end)
mp.observe_property("pause", "bool", function() if mode == "player" then request_render() end end)
mp.observe_property("idle-active", "bool", function(_, idle)
    if idle and mode == "player" and not pending_load then enter_browser(state.last_played) end
end)
mp.observe_property("volume", "number", function(_, v)
    if v then state.volume = v end
end)
if state.volume then mp.set_property_number("volume", state.volume) end

-- Действия плеера
local function show_osd(sec) osd_until = now() + (sec or 3); request_render() end

local function toggle_pause()
    mp.set_property_bool("pause", not mp.get_property_bool("pause"))
    show_osd(3)
end

local function seek(d)
    mp.command_native({ "seek", tostring(d), "relative" })
    if now() - seek_fx.t > 0.9 or (seek_fx.total > 0) ~= (d > 0) then seek_fx.total = 0 end
    seek_fx.total, seek_fx.t = seek_fx.total + d, now()
    show_osd(3)
end

local function playlist_step(d)
    local pos = mp.get_property_number("playlist-pos", 0)
    local count = mp.get_property_number("playlist-count", 1)
    if pos + d < 0 then toast("Это первый файл"); return end
    if pos + d >= count then toast("Это последний файл"); return end
    mp.command_native({ d > 0 and "playlist-next" or "playlist-prev" })
    show_osd(3)
end

local function change_volume(d)
    mp.command_native({ "add", "volume", tostring(d) })
    vol_until = now() + 1.4
    request_render()
end

local function chan_label(n)
    if not n then return nil end
    return ({ [1] = "Моно", [2] = "Стерео", [6] = "5.1", [8] = "7.1" })[n] or (n .. " кан.")
end

local function tracks(kind)
    local t = {}
    for _, tr in ipairs(mp.get_property_native("track-list") or {}) do
        if tr.type == kind then t[#t + 1] = tr end
    end
    return t
end

local function track_desc(tr)
    local p = {}
    if tr.lang then p[#p + 1] = tr.lang:upper() end
    if tr.title then p[#p + 1] = tr.title end
    local codec = tr.codec and tr.codec:upper()
    local ch = chan_label(tr["demux-channel-count"])
    if codec and ch then codec = codec .. " " .. ch end
    if codec then p[#p + 1] = codec end
    if #p == 0 then return "Дорожка " .. tr.id end
    return table.concat(p, " · ")
end

local function cycle_track(kind, prop, label)
    local list = tracks(kind)
    if #list == 0 then toast(kind == "audio" and "Нет аудиодорожек" or "Нет субтитров"); return end
    if kind == "audio" and #list == 1 then toast("Аудио: " .. track_desc(list[1]) .. " — единственная дорожка"); return end
    mp.command_native({ "cycle", prop })
    mp.add_timeout(0.12, function()
        local id = tonumber(mp.get_property(prop))
        if not id then toast(label .. ": выкл"); return end
        for i, tr in ipairs(list) do
            if tr.id == id then toast(string.format("%s %d/%d: %s", label, i, #list, track_desc(tr)), 2.5); return end
        end
    end)
end

local function toggle_fill()
    local p = mp.get_property_number("panscan", 0)
    mp.set_property_number("panscan", p > 0 and 0 or 1)
    toast(p > 0 and "Масштаб: вписать в экран" or "Масштаб: заполнить экран", 1.5)
end

local function toggle_slideshow()
    if slideshow_timer then
        stop_slideshow()
        toast("Слайд-шоу остановлено", 1.5)
    else
        slideshow_timer = mp.add_periodic_timer(o.slideshow, function()
            local pos = mp.get_property_number("playlist-pos", 0)
            local count = mp.get_property_number("playlist-count", 1)
            if pos + 1 >= count then stop_slideshow(); toast("Слайд-шоу завершено"); return end
            mp.command_native({ "playlist-next" })
        end)
        toast("Слайд-шоу: " .. o.slideshow .. " с на фото", 1.5)
    end
end

local function zoom_image(d)
    local z = clamp(mp.get_property_number("video-zoom", 0) + d, 0, 3)
    mp.set_property_number("video-zoom", z)
end

local function player_back()
    if info_open then info_open = false; request_render(); return end
    local path = cur.path
    enter_browser(path)
    mp.command_native({ "stop" })
end

local function player_click()
    if handle_hits() then return end
    if cur.kind == "image" then show_osd(3); return end
    if now() < osd_until or mp.get_property_bool("pause") then toggle_pause() else show_osd(3) end
end

---------------------------------------------------------------------------
-- Управление
---------------------------------------------------------------------------

local K = {
    up = { "UP", "GAMEPAD_DPAD_UP", "GAMEPAD_LEFT_STICK_UP" },
    down = { "DOWN", "GAMEPAD_DPAD_DOWN", "GAMEPAD_LEFT_STICK_DOWN" },
    left = { "LEFT", "GAMEPAD_DPAD_LEFT", "GAMEPAD_LEFT_STICK_LEFT" },
    right = { "RIGHT", "GAMEPAD_DPAD_RIGHT", "GAMEPAD_LEFT_STICK_RIGHT" },
    ok = { "ENTER", "KP_ENTER", "GAMEPAD_ACTION_DOWN" },
    back = { "ESC", "BS", "GAMEPAD_ACTION_RIGHT", "MBTN_RIGHT", "MBTN_BACK" },
    x = { "x", "GAMEPAD_ACTION_LEFT" },
    y = { "y", "GAMEPAD_ACTION_UP" },
    lb = { "PGUP", "GAMEPAD_LEFT_SHOULDER" },
    rb = { "PGDWN", "GAMEPAD_RIGHT_SHOULDER" },
    lt = { "HOME", "GAMEPAD_LEFT_TRIGGER" },
    rt = { "END", "GAMEPAD_RIGHT_TRIGGER" },
    select = { "TAB", "GAMEPAD_BACK" },
    start = { "m", "GAMEPAD_START" },
    l3 = { "r", "GAMEPAD_LEFT_STICK" },
    r3 = { "f", "GAMEPAD_RIGHT_STICK" },
    space = { "SPACE", "p" },
    quit = { "CLOSE_WIN", "Ctrl+q" },
}

local active_bindings = {}
set_bindings = function(map)
    for _, name in ipairs(active_bindings) do mp.remove_key_binding(name) end
    active_bindings = {}
    for i, b in ipairs(map) do
        for j, key in ipairs(b[1]) do
            local name = "deckplayer_" .. i .. "_" .. j
            mp.add_forced_key_binding(key, name, b[2], { repeatable = b[3] == true })
            active_bindings[#active_bindings + 1] = name
        end
    end
end

local nav, nav_jump -- раскладка и навигация по сетке — в рендере браузера

local function browser_back()
    if go_back() then return end
    if now() < B.quit_until then mp.command("quit"); return end
    B.quit_until = now() + 2.5
    toast("Нажмите B ещё раз, чтобы выйти", 2.5)
end

local function reload_keep_focus()
    local it = B.items[B.cursor]
    load_items()
    if it then focus_path(it.path) end
    request_render()
end

browser_bindings = function()
    return {
        { K.up, function() nav("up") end, true },
        { K.down, function() nav("down") end, true },
        { K.left, function() nav("left") end, true },
        { K.right, function() nav("right") end, true },
        { K.lb, function() nav_jump("up") end, true },
        { K.rb, function() nav_jump("down") end, true },
        { K.lt, function() nav_jump("first") end },
        { K.rt, function() nav_jump("last") end },
        { K.ok, activate },
        { K.back, browser_back },
        { K.x, function() play_folder(false) end },
        { K.y, function()
            state.sort = state.sort % #SORTS + 1
            reload_keep_focus()
            toast("Сортировка: " .. SORTS[state.sort], 1.5)
        end },
        { K.select, function()
            state.show_all = not state.show_all
            reload_keep_focus()
            toast(state.show_all and "Показываются все файлы" or "Только медиафайлы", 1.5)
        end },
        { K.start, function() reload_keep_focus(); toast("Список обновлён", 1.2) end },
        { K.quit, function() mp.command("quit") end },
        { { "MBTN_LEFT" }, function() handle_hits() end },
        { { "WHEEL_UP" }, function() nav("up") end },
        { { "WHEEL_DOWN" }, function() nav("down") end },
    }
end

player_bindings = function()
    local function img() return cur.kind == "image" end
    return {
        { K.ok, function() if img() then toggle_slideshow() else toggle_pause() end end },
        { K.space, toggle_pause },
        { K.start, function() if img() then toggle_slideshow() else toggle_pause() end end },
        { K.back, player_back },
        { K.left, function() if img() then playlist_step(-1) else seek(-o.seek_small) end end, true },
        { K.right, function() if img() then playlist_step(1) else seek(o.seek_small) end end, true },
        { K.lt, function() if img() then playlist_step(-1) else seek(-o.seek_big) end end, true },
        { K.rt, function() if img() then playlist_step(1) else seek(o.seek_big) end end, true },
        { K.lb, function() playlist_step(-1) end },
        { K.rb, function() playlist_step(1) end },
        { K.up, function() if img() then zoom_image(0.25) else change_volume(5) end end, true },
        { K.down, function() if img() then zoom_image(-0.25) else change_volume(-5) end end, true },
        { K.x, function() cycle_track("audio", "aid", "Аудио") end },
        { K.y, function() cycle_track("sub", "sid", "Субтитры") end },
        { K.select, function() info_open = not info_open; request_render() end },
        { K.l3, function() mp.command_native({ "seek", "0", "absolute" }); toast("С начала", 1.2) end },
        { K.r3, toggle_fill },
        { K.quit, function() mp.command("quit") end },
        { { "MBTN_LEFT" }, player_click },
        { { "MOUSE_MOVE" }, function() if now() > osd_until then show_osd(2.5) end end },
        { { "WHEEL_UP" }, function() change_volume(5) end },
        { { "WHEEL_DOWN" }, function() change_volume(-5) end },
    }
end

---------------------------------------------------------------------------
-- Приём файлов по Wi-Fi: deck-receiver.py — HTTP-сервер со страницей загрузки
---------------------------------------------------------------------------

local function receiver_start()
    if R.running then return end
    local script = mp.command_native({ "expand-path", "~~/bin/deck-receiver.py" })
    if not script or not utils.file_info(script) then
        R.error = "Не найден deck-receiver.py"
        return
    end
    local sock = ensure_ipc()
    R.running, R.error, R.url, R.host, R.current = true, nil, nil, nil, nil
    R.proc = mp.command_native_async({ name = "subprocess",
        args = { o.python, script, sock, RECV_DIR, tostring(o.receiver_port) },
        playback_only = false, capture_stdout = true, capture_stderr = true }, function(_, res)
        R.running, R.proc, R.url, R.host, R.current = false, nil, nil, nil, nil
        if res and not res.killed_by_us and res.status ~= 0 then
            R.error = R.error or ("Сервер приёма остановился (код " .. tostring(res.status) .. ")")
            msg.warn("deck-receiver: " .. tostring(res.stderr or res.error_string))
        end
        request_render()
    end)
end

local function receiver_stop()
    if R.proc then mp.abort_async_command(R.proc) end
    R.proc, R.running, R.url, R.host, R.current = nil, false, nil, nil, nil
end

local function toggle_receiver()
    if R.running then
        receiver_stop()
        toast("Приём по Wi-Fi выключен", 1.5)
    else
        receiver_start()
    end
    request_render()
end

local function close_wifi()
    B.screen = nil
    set_bindings(browser_bindings())
    load_items()
    focus_path("wifi:")
    request_render()
end
B.close_screen = close_wifi

open_wifi = function()
    B.screen = "wifi"
    set_bindings({
        { K.ok, function() B.open_received() end },
        { K.back, close_wifi },
        { K.left, close_wifi },
        { K.y, toggle_receiver },
        { K.quit, function() mp.command("quit") end },
        { { "MBTN_LEFT" }, function() handle_hits() end },
    })
    receiver_start()
    request_render()
end

B.open_received = function()
    close_wifi()
    mp.command_native({ name = "subprocess", args = { "mkdir", "-p", RECV_DIR },
        playback_only = false, capture_stdout = true, capture_stderr = true })
    load_items()
    focus_path(RECV_DIR)
    open_dir({ path = RECV_DIR, title = "Принятые по Wi-Fi", root = true, sub = "Steam Deck · ~/Videos/Deck Player" })
end

mp.register_script_message("deck-receiver", function(line)
    local ev = utils.parse_json(line or "")
    if type(ev) ~= "table" then return end
    if ev.event == "ready" then
        R.url, R.host, R.free = ev.url, ev.host, ev.free
    elseif ev.event == "progress" then
        R.current = { name = ev.name, done = ev.done or 0, total = ev.total or 0, speed = ev.speed or 0 }
    elseif ev.event == "received" then
        R.current = nil
        R.free = ev.free or R.free
        table.insert(R.recent, 1, { name = ev.name, size = ev.size })
        while #R.recent > 20 do table.remove(R.recent) end
        if mode == "browser" then
            if B.screen ~= "wifi" then toast("Получено: " .. tostring(ev.name), 2.5) end
            if B.path and (B.path == RECV_DIR or starts_with(B.path, RECV_DIR .. "/")) then reload_keep_focus() end
        end
    elseif ev.event == "error" then
        R.current = nil
        toast("Ошибка приёма: " .. tostring(ev.message), 3.5)
    elseif ev.event == "fatal" then
        R.error = tostring(ev.message)
    end
    if mode == "browser" then request_render() end
end)

---------------------------------------------------------------------------
-- Рендер: браузер
---------------------------------------------------------------------------

local FOOT_H = 72
local render_browser, draw_spinner
do
local GAP = 20
local GRID_TOP, HOME_TOP = 336, 200
local HERO_Y, HERO_H = 84, 240

local KIND_LABEL = { dir = "ПАПКА", video = "ВИДЕО", audio = "МУЗЫКА", image = "ФОТО", book = "КНИГА",
    doc = "ДОКУМЕНТ", other = "ФАЙЛ" }

local function grid_cols() return math.max(3, math.floor((W - 96 + GAP) / 240)) end
local function card_w() local c = grid_cols(); return math.floor((W - 96 - GAP * (c - 1)) / c) end
local function card_th() return round(card_w() * 9 / 16) end

-- Содержимое папки для карточки: счётчики и картинка-обложка
-- (poster/cover/folder.jpg, иначе первое видео, фото или трек)
local function dir_info(path, shallow)
    local c = dir_cache[path]
    if c then return c end
    c = { files = 0, dirs = 0, kinds = {} }
    local best = {}
    for _, n in ipairs(utils.readdir(path, "files") or {}) do
        if n:sub(1, 1) ~= "." then
            local k, _, base = name_kind(n)
            if k == "txt" then
                local fi = utils.file_info(join(path, n))
                k = (fi and fi.size or 0) >= EXT.txt_min and "book" or nil
            elseif k == "other" then k = nil end
            if k == "image" and COVER_NAMES[lower(base)] then
                c.cover = n
            elseif k then
                c.files = c.files + 1
                c.kinds[k] = (c.kinds[k] or 0) + 1
                local key = sort_key(n)
                if not best[k] or key < best[k][1] then best[k] = { key, n } end
            end
        end
    end
    local subs = {}
    for _, n in ipairs(utils.readdir(path, "dirs") or {}) do
        if n:sub(1, 1) ~= "." and not SKIP[n] then c.dirs = c.dirs + 1; subs[#subs + 1] = n end
    end
    local pick = c.cover or (best.video and best.video[2]) or (best.image and best.image[2]) or (best.audio and best.audio[2])
        or (best.book and best.book[2])
    if pick then
        local p = join(path, pick)
        local fi = utils.file_info(p)
        c.src = { path = p, kind = kind_of(p), size = fi and fi.size, mtime = fi and fi.mtime }
    elseif not shallow and #subs > 0 then
        -- папка из одних подпапок (сезоны, альбомы): обложка первой подпапки
        table.sort(subs, function(x, y) return sort_key(x) < sort_key(y) end)
        for i = 1, math.min(#subs, 4) do
            local sc = dir_info(join(path, subs[i]), true)
            if sc.src then c.src = sc.src; break end
        end
    end
    dir_cache[path] = c
    return c
end

local function dir_summary(c)
    local p = {}
    if c.dirs > 0 then p[#p + 1] = c.dirs .. " " .. plural(c.dirs, "папка", "папки", "папок") end
    if c.kinds.video then p[#p + 1] = c.kinds.video .. " видео" end
    if c.kinds.audio then p[#p + 1] = c.kinds.audio .. " " .. plural(c.kinds.audio, "трек", "трека", "треков") end
    if c.kinds.image then p[#p + 1] = c.kinds.image .. " фото" end
    if c.kinds.book then p[#p + 1] = c.kinds.book .. " " .. plural(c.kinds.book, "книга", "книги", "книг") end
    if c.kinds.doc then p[#p + 1] = c.kinds.doc .. " " .. plural(c.kinds.doc, "документ", "документа", "документов") end
    if #p == 0 then return "Нет медиафайлов" end
    return table.concat(p, " · ")
end

local function fmt_dur(t)
    if not t then return nil end
    t = math.floor(t + 0.5)
    local h, m = math.floor(t / 3600), math.floor(t / 60) % 60
    if h > 0 then return h .. " ч " .. m .. " мин" end
    if m > 0 then return m .. " мин" end
    return t .. " с"
end

local function res_label(w, h)
    if not w or not h then return nil end
    if w >= 3800 or h >= 2100 then return "4K" end
    if w >= 2500 or h >= 1400 then return "1440p" end
    if w >= 1900 or h >= 1000 then return "1080p" end
    if w >= 1200 or h >= 700 then return "720p" end
    return "SD"
end

-- Источник картинки для элемента (файл или обложка папки)
local function src_of(it)
    if not it or it.wifi or it.root then return nil end
    if it.is_dir then return dir_info(it.path).src end
    if it.kind == "other" or it.kind == "doc" then return nil end
    return it
end

local function ambient_for(it)
    if not it then return C.accent end
    local src = src_of(it)
    if src then
        local file, st, pw, ph = thumb_file(src, card_w(), card_th(), "card12", false)
        if st == "ready" then
            local c = thumb_color(file, pw, ph)
            if c then return c end
        end
    end
    if it.is_dir and not it.root then return C.accent end
    return kind_color(it.icon or it.kind)
end

---------------------------------------------------------------------------
-- Раскладка: где стоит каждый элемент, ряды для навигации крестовиной
---------------------------------------------------------------------------

local function compute_layout()
    local L = { cells = {}, rows = {}, rowpad = {}, labels = {}, notes = {} }
    local cols, cw, th = grid_cols(), card_w(), card_th()
    local y, pad = 0, 0
    local function add_grid(first, last, h, gap)
        local row = {}
        for i = first, last do
            row[#row + 1] = i
            if #row == cols or i == last then
                local r = #L.rows + 1
                L.rows[r], L.rowpad[r] = row, pad
                for ri, idx in ipairs(row) do
                    L.cells[idx] = { x = 48 + (ri - 1) * (cw + GAP), y = y, w = cw, h = h, r = r, ri = ri }
                end
                pad = 0
                y = y + h
                if i ~= last then y = y + gap end
                row = {}
            end
        end
    end
    if B.path then
        L.top = GRID_TOP
        add_grid(1, #B.items, th + 58, 18)
    else
        L.top = HOME_TOP
        local n_cont, has_drive = 0, false
        for _, it in ipairs(B.items) do
            if it.cont then n_cont = n_cont + 1 end
            if it.drive then has_drive = true end
        end
        if n_cont > 0 then
            L.labels[#L.labels + 1] = { y = y, text = "Продолжить" }
            y, pad = y + 38, 38
            add_grid(1, n_cont, th + 58, 18)
            y = y + 24
        end
        L.labels[#L.labels + 1] = { y = y, text = "Медиатека" }
        y, pad = y + 38, 38
        if not has_drive then
            L.notes[#L.notes + 1] = { y = y, h = 64 }
            y, pad = y + 80, pad + 80
        end
        add_grid(n_cont + 1, #B.items, n_cont > 0 and 108 or 136, 16)
    end
    L.bottom = H - FOOT_H - 8
    L.height = y
    return L
end

local function ensure_visible(L)
    local key = (B.path or "") .. "|" .. tostring(B.screen)
    if B.scroll_key ~= key then B.scroll, B.scroll_key = 0, key end
    local c = L.cells[B.cursor]
    local vh = L.bottom - L.top
    local s = B.scroll or 0
    if c then
        local top = c.y - (L.rowpad[c.r] or 0)
        if top < s then s = top end
        if c.y + c.h > s + vh then s = c.y + c.h - vh end
    end
    B.scroll = clamp(s, 0, math.max(0, L.height - vh))
end

nav = function(dir)
    if #B.items == 0 then return end
    local L = compute_layout()
    local c = L.cells[B.cursor]
    if not c then B.cursor = 1; request_render(); return end
    local target
    if dir == "left" or dir == "right" then
        target = L.rows[c.r][c.ri + (dir == "left" and -1 or 1)]
    else
        local row = L.rows[c.r + (dir == "up" and -1 or 1)]
        if row then
            local cx, best = c.x + c.w / 2, nil
            for _, i in ipairs(row) do
                local d = math.abs(L.cells[i].x + L.cells[i].w / 2 - cx)
                if not best or d < best then best, target = d, i end
            end
        end
    end
    if target and target ~= B.cursor then
        B.cursor = target
        request_render()
    end
end

nav_jump = function(d)
    if #B.items == 0 then return end
    if d == "first" then B.cursor = 1 elseif d == "last" then B.cursor = #B.items
    else for _ = 1, 2 do nav(d) end end
    request_render()
end

---------------------------------------------------------------------------
-- Рендер: браузер
---------------------------------------------------------------------------

local function crumb_text()
    if B.screen or not B.path then return "DECK PLAYER" end
    local parts = {}
    if B.root then
        parts[1] = B.root.label
        local rel = B.path:sub(#B.root.path + 2)
        for p in rel:gmatch("[^/]+") do parts[#parts + 1] = p end
        parts[#parts] = nil
    else
        parts[1] = B.path
    end
    if #parts == 0 then return ((B.root and B.root.sub or ""):gsub("%s·.*$", "")) end
    return table.concat(parts, "  ›  ")
end

local function title_text()
    if B.screen == "wifi" then return "Приём по Wi-Fi" end
    if not B.path then return "Медиатека" end
    if B.root and B.path == B.root.path then return B.root.label end
    return basename(B.path)
end

local function draw_logo(a, x, y, s)
    local r = s * 0.3
    local d = rrect(x, y, s, s, r)
    a:shape(d, C.accent, 0)
    a:shape(circle(x + s, y + s, s * 0.9), C.violet, 0x20, "\\blur" .. round(s * 0.35) .. "\\clip(" .. d .. ")")
    icon(a, "play", x + s / 2 + s * 0.04, y + s / 2, s * 0.5, C.white, 0)
end

local function draw_header(a)
    draw_logo(a, 48, 26, 44)
    local tx = 108
    local maxw = W - tx - 220
    local crumb = crumb_text()
    if text_width(crumb, 14) > maxw then
        -- обрезаем слева, чтобы было видно текущий уровень
        local chars = {}
        for ch in utf8_iter(crumb) do chars[#chars + 1] = ch end
        local s, w = "", text_width("… ", 14)
        for i = #chars, 1, -1 do
            local cw = char_w(chars[i]) * 14
            if w + cw > maxw then break end
            s = chars[i] .. s; w = w + cw
        end
        crumb = "… " .. s
    end
    a:text(tx, 36, crumb, 14, C.muted, { bold = true, sp = 0.6 })
    a:text(tx, 62, fit(title_text(), 24, maxw), 24, C.text, { bold = true })
    if B.path or B.screen then
        add_hit(40, 16, tx + 260, 84, function() if B.screen then B.close_screen() else go_back() end end)
    end
    draw_status(a, 46)
end

local MONTHS = { "января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября", "октября", "ноября", "декабря" }
local WDAYS = { "Воскресенье", "Понедельник", "Вторник", "Среда", "Четверг", "Пятница", "Суббота" }

local function draw_home_header(a)
    draw_logo(a, 48, 26, 44)
    a:text(108, 48, "Deck Player", 22, C.text, { bold = true })
    draw_status(a, 46)
    local t = os.date("*t")
    local hr = t.hour
    local greet = (hr < 5 and "Доброй ночи") or (hr < 12 and "Доброе утро") or (hr < 18 and "Добрый день")
        or (hr < 23 and "Добрый вечер") or "Доброй ночи"
    a:text(48, 130, greet, 42, C.text, { bold = true })
    local drives = {}
    for _, it in ipairs(B.items) do if it.drive then drives[#drives + 1] = it.title end end
    local sub = WDAYS[t.wday] .. ", " .. t.day .. " " .. MONTHS[t.month]
    local status, scol
    if #drives > 0 then
        status = (#drives == 1 and "Подключено: " or "Подключены: ") .. table.concat(drives, ", ")
        scol = C.ok
    else
        status, scol = "Флешка не подключена", C.muted
    end
    a:text(48, 172, sub, 19, C.text2)
    local sx = 48 + text_width(sub, 19) + 22
    a:shape(circle(sx, 172, 4.5), scol, 0)
    a:text(sx + 14, 172, fit(status, 19, W - sx - 80), 19, scol, { bold = #drives > 0 })
end

local function draw_footer(a, list)
    local y = H - FOOT_H / 2
    draw_hints(a, 48, y, list)
    if B.path and #B.items > 0 then
        a:text(W - 48, y, B.cursor .. " / " .. #B.items, 18, C.muted, { an = 6, bold = true })
    end
end

-- Кнопка-«таблетка» с глифом кнопки геймпада
local function draw_pill(a, x, y, btn, label, primary, fn)
    local fs, h = 18, 44
    local w = 12 + 26 + 10 + text_width(label, fs) + 22
    if primary then
        a:shape(rrect(x, y - h / 2, w, h, h / 2), C.white, 0)
    else
        a:shape(rrect(x, y - h / 2, w, h, h / 2), C.white, 0xD4)
    end
    a:shape(circle(x + 25, y, 13), primary and C.bg or C.text, 0)
    a:text(x + 25, y + 1, btn, 15, primary and C.white or C.bg, { an = 5, bold = true })
    a:text(x + 48, y, label, fs, primary and C.bg or C.text, { bold = true })
    if fn then add_hit(x, y - h / 2, x + w, y + h / 2, fn) end
    return x + w
end
Book.pill = draw_pill

local function item_sub(it)
    if it.wifi then
        if R.url then return "Включён · " .. R.url, C.wifi end
        return "Файлы с компьютера", C.muted
    end
    return it.sub or "", C.muted
end

-- Подпись под карточкой: прогресс, длительность, исполнитель, формат
local function book_pct(it)
    local bk = state.books[it.path]
    return type(bk) == "table" and bk.pct or nil, type(bk) == "table" and bk.done
end

local function card_sub(it)
    if it.is_dir then return dir_summary(dir_info(it.path)), C.muted end
    if it.kind == "book" then
        local pct, done = book_pct(it)
        if done then return "Прочитано", C.ok, true end
        if pct and pct > 0 then return "Прочитано " .. math.max(1, round(pct * 100)) .. "%", C.accent end
        local bi = Book.get(it)
        local parts = {}
        if bi and bi.author and bi.author ~= "" then parts[#parts + 1] = bi.author
        elseif it.size then parts[#parts + 1] = fmt_size(it.size) end
        parts[#parts + 1] = (it.ext or ""):upper()
        return table.concat(parts, " · "), C.muted
    end
    local pr = state.progress[it.path]
    if pr and pr.pos and pr.dur and pr.dur > 0 then return "Осталось " .. fmt_dur(pr.dur - pr.pos), C.accent end
    if state.watched[it.path] then return "Просмотрено", C.ok, true end
    local m = get_meta(it)
    local parts = {}
    if m and m.dur and m.dur > 0 and it.kind ~= "image" then
        parts[#parts + 1] = it.kind == "audio" and fmt_time(m.dur) or fmt_dur(m.dur)
    end
    if it.kind == "audio" and m and m.artist then parts[#parts + 1] = m.artist end
    if it.kind == "image" and m and m.w then parts[#parts + 1] = m.w .. "×" .. m.h end
    if #parts == 0 and it.size then parts[#parts + 1] = fmt_size(it.size) end
    if it.ext then parts[#parts + 1] = it.ext:upper() end
    return table.concat(parts, " · "), C.muted
end

local function select_ring(a, x, y, w, h, r, amb)
    a:shape(rrect(x - 10, y - 6, w + 20, h + 20, r + 10), amb, 0x70, "\\blur18")
    a:shape(rrect(x - 4, y - 4, w + 8, h + 8, r + 4), C.white, 0)
end

local function draw_card(a, it, idx, x, y, w, sel, slot, amb)
    local th = round(w * 9 / 16)
    local kc = kind_color(it.kind)
    if sel then select_ring(a, x, y, w, th, 12, amb) end
    local d = rrect(x, y, w, th, 12)
    a:shape(d, "#161D28", 0)
    a:shape(circle(x + w * 0.85, y + th * 0.05, w * 0.55), kc, sel and 0x98 or 0xB8, "\\blur34\\clip(" .. d .. ")")
    local bi = it.kind == "book" and Book.get(it) or nil
    if it.kind == "book" then
        local ch = th - 18
        Book.gen_cover(a, x + (w - ch * 0.68) / 2, y + 9, ch * 0.68, ch, bi and bi.title or it.title, bi and bi.author)
    else
        icon(a, it.kind, x + w / 2, y + th / 2, 40, kc, 0)
    end
    local src = src_of(it)
    if src then
        local file, st, pw, ph = thumb_file(src, w, th, "card12", true)
        if st == "ready" then thumb_show(slot, file, x, y, pw, ph) end
    end
    local pr = state.progress[it.path]
    local frac = pr and pr.pos and pr.dur and pr.dur > 0 and pr.pos / pr.dur or nil
    if it.kind == "book" then
        local pct, done = book_pct(it)
        if pct and pct > 0 and not done then frac = pct end
    end
    local ty = y + th + 24
    if frac then
        a:shape(rrect(x + 2, y + th + 7, w - 4, 4, 2), C.white, 0xC8)
        a:shape(rrect(x + 2, y + th + 7, math.max(4, (w - 4) * clamp(frac, 0, 1)), 4, 2), C.accent, 0)
        ty = ty + 6
    end
    local tx, maxw = x + 2, w - 4
    if it.is_dir then
        icon(a, "dir", x + 10, ty, 16, sel and C.text or C.dir, 0)
        tx, maxw = x + 24, w - 26
    end
    local title = it.title
    if it.kind == "audio" then
        local m = get_meta(it)
        if m and m.title then title = m.title end
    elseif bi and bi.title then
        title = bi.title
    end
    a:text(tx, ty, fit(title, 18, maxw), 18, sel and C.text or C.text2, { bold = true })
    local sub, scol, check = card_sub(it)
    local sx = x + 2
    if check then
        icon(a, "check", x + 9, ty + 23, 13, C.ok, 0)
        sx = x + 22
    end
    a:text(sx, ty + 23, fit(sub, 15, x + w - sx), 15, scol, { bold = scol ~= C.muted })
    add_hit(x - 6, y - 6, x + w + 6, y + th + 58, function()
        if B.cursor == idx then activate() else B.cursor = idx; request_render() end
    end)
end

local function draw_tile(a, it, idx, x, y, w, h, sel, amb)
    local kc = kind_color(it.icon or it.kind)
    if sel then select_ring(a, x, y, w, h, 16, amb) end
    local d = rrect(x, y, w, h, 16)
    a:shape(d, "#151B25", 0)
    a:shape(circle(x + w * 0.95, y + h * 0.1, w * 0.62), kc, sel and 0x70 or 0x9C, "\\blur40\\clip(" .. d .. ")")
    a:shape(circle(x + 36, y + 36, 21), kc, 0xA8)
    icon(a, it.icon or it.kind, x + 36, y + 36, 24, kc, 0)
    if it.wifi and R.running then
        a:shape(rrect(x + w - 60, y + 22, 46, 24, 12), C.wifi, 0x30)
        a:text(x + w - 37, y + 35, "ВКЛ", 13, C.bg, { an = 5, bold = true })
    end
    a:text(x + 18, y + h - 42, fit(it.title, 19, w - 30), 19, C.text, { bold = true })
    local sub, scol = item_sub(it)
    a:text(x + 18, y + h - 18, fit(sub, 14, w - 30), 14, scol == C.muted and C.text2 or scol, { alpha = scol == C.muted and 0x40 or 0 })
    add_hit(x - 6, y - 6, x + w + 6, y + h + 6, function()
        if B.cursor == idx then activate() else B.cursor = idx; request_render() end
    end)
end

-- Большая шапка над сеткой: выбранный файл крупно, его кадр на фоне
local function draw_hero(a, it)
    if not it then return end
    local kc = kind_color(it.kind)
    local hx = round(W * 0.4)
    local hw = W - hx
    local src = src_of(it)
    local shown = false
    local bi = it.kind == "book" and Book.get(it) or nil
    if it.kind == "book" then
        -- книга: обложка стоит «на полке» справа, за ней мягкий свет её цвета
        local ch = HERO_H - 16
        local cw = round(ch * 0.66)
        local cx, cy = W - 48 - cw - 70, HERO_Y + 6
        a:shape(circle(cx + cw / 2, cy + ch / 2, ch * 0.75), kc, 0xB8, "\\blur80")
        Book.gen_cover(a, cx, cy, cw, ch, bi and bi.title or it.title, bi and bi.author)
        local file, st, pw, ph = thumb_file(it, cw, ch, "card6", true, true)
        if st == "ready" then thumb_show(1, file, cx, cy, pw, ph) end
        shown = true
    elseif src and not thumbs.plain then
        local file, st, pw, ph = thumb_file(src, hw, HERO_H, "hero2", true, true)
        if st == "ready" then thumb_show(1, file, hx, HERO_Y, pw, ph); shown = true end
    end
    if not shown then
        a:shape(circle(hx + hw * 0.62, HERO_Y + HERO_H * 0.5, 150), kc, 0xD8, "\\blur70")
        icon(a, it.kind, hx + hw * 0.62, HERO_Y + HERO_H * 0.5, 120, kc, 0xB8)
    end

    local x, maxw = 48, hx - 40
    local y = 118
    local eyebrow = KIND_LABEL[it.kind] or "ФАЙЛ"
    if it.ext then eyebrow = eyebrow .. "  ·  " .. it.ext:upper() end
    a:shape(circle(x + 5, y, 5), kc, 0)
    a:text(x + 18, y, eyebrow, 14, kc, { bold = true, sp = 1.5 })
    y = y + 42
    local m = (not it.is_dir) and get_meta(it) or nil
    local title = it.title
    if it.kind == "audio" and m and m.title then title = m.title end
    if bi and bi.title then title = bi.title end
    local lines = wrap2(title, 36, maxw)
    for _, line in ipairs(lines) do
        a:text(x, y, line, 36, C.text, { bold = true })
        y = y + 42
    end
    local parts, pill = {}, nil
    if it.is_dir then
        parts[1] = dir_summary(dir_info(it.path))
    elseif it.kind == "book" then
        if bi and bi.author and bi.author ~= "" then parts[#parts + 1] = bi.author end
        parts[#parts + 1] = fmt_size(it.size)
    else
        if m and it.kind ~= "doc" then
            if it.kind == "audio" then
                if m.artist then parts[#parts + 1] = m.artist end
                if m.album then parts[#parts + 1] = m.album end
            end
            if m.dur and m.dur > 0 and it.kind ~= "image" then
                parts[#parts + 1] = it.kind == "audio" and fmt_time(m.dur) or fmt_dur(m.dur)
            end
            if it.kind == "video" then pill = res_label(m.w, m.h)
            elseif it.kind == "image" and m.w then parts[#parts + 1] = m.w .. "×" .. m.h end
        end
        parts[#parts + 1] = fmt_size(it.size)
    end
    if it.mtime then parts[#parts + 1] = os.date("%d.%m.%Y", it.mtime) end
    local my, mx = y - 2, x
    if pill then
        local pw = text_width(pill, 14) + 18
        a:shape(rrect(mx, my - 12, pw, 24, 6), C.text, 0x10)
        a:shape(rrect(mx + 1.5, my - 10.5, pw - 3, 21, 4.5), C.bg, 0x10)
        a:text(mx + pw / 2, my + 1, pill, 14, C.text, { an = 5, bold = true })
        mx = mx + pw + 14
    end
    a:text(mx, my, fit(table.concat(parts, "  ·  "), 18, maxw - (mx - x)), 18, C.text2)
    y = my + 34
    local pr = state.progress[it.path]
    local pct, done = book_pct(it)
    if it.kind == "book" then pr = pct and pct > 0 and not done end
    if #lines == 1 then
        if it.kind == "book" then
            if done then
                icon(a, "check", x + 8, y, 15, C.ok, 0)
                a:text(x + 24, y, "Прочитано", 16, C.ok, { bold = true })
            elseif pr then
                local bw = 200
                a:shape(rrect(x, y - 3, bw, 6, 3), C.white, 0xC8)
                a:shape(rrect(x, y - 3, math.max(6, bw * clamp(pct, 0, 1)), 6, 3), C.accent, 0)
                a:text(x + bw + 14, y, "Прочитано " .. math.max(1, round(pct * 100)) .. "%", 16, C.accent, { bold = true })
            elseif bi and bi.annotation then
                a:text(x, y, fit(bi.annotation, 16, maxw), 16, C.muted)
            end
        elseif pr and pr.pos and pr.dur and pr.dur > 0 then
            local bw = 200
            a:shape(rrect(x, y - 3, bw, 6, 3), C.white, 0xC8)
            a:shape(rrect(x, y - 3, math.max(6, bw * clamp(pr.pos / pr.dur, 0, 1)), 6, 3), C.accent, 0)
            a:text(x + bw + 14, y, "Осталось " .. fmt_dur(pr.dur - pr.pos), 16, C.accent, { bold = true })
        elseif state.watched[it.path] then
            icon(a, "check", x + 8, y, 15, C.ok, 0)
            a:text(x + 24, y, "Просмотрено", 16, C.ok, { bold = true })
        end
    end
    local label = (it.is_dir and "Открыть") or (pr and "Продолжить") or (it.kind == "image" and "Смотреть")
        or (it.kind == "audio" and "Слушать") or (it.kind == "book" and "Читать")
        or (it.kind == "doc" and "Не поддерживается") or "Смотреть"
    local bx = draw_pill(a, x, 300, "A", label, it.kind ~= "doc", activate)
    if first_media_kind() then
        draw_pill(a, bx + 14, 300, "X", "Всё подряд", false, function() play_folder(false) end)
    end
end

local function draw_empty(a, kind, title, sub)
    local cy = H / 2 - 20
    a:shape(circle(W / 2, cy - 40, 64), kind_color(kind), 0xD0)
    icon(a, kind, W / 2, cy - 40, 60, kind_color(kind), 0)
    a:text(W / 2, cy + 64, title, 30, C.text, { an = 5, bold = true })
    a:text(W / 2, cy + 104, sub, 19, C.muted, { an = 5 })
end

draw_spinner = function(a, cx, cy)
    local t = now()
    for i = 0, 7 do
        local ang = i / 8 * math.pi * 2
        local phase = ((t * 8) - i) % 8
        local alpha = clamp(math.floor(phase * 28), 0, 0xE0)
        a:shape(circle(cx + math.cos(ang) * 22, cy + math.sin(ang) * 22, 5), C.white, alpha)
    end
end

local function render_wifi(a)
    draw_bg(a, C.wifi)
    draw_header(a)
    local x0, y0, cw, ch = 48, 112, W - 96, 268
    local d = rrect(x0, y0, cw, ch, 24)
    a:shape(d, C.wifi, 0xB0, "\\blur22")
    a:shape(d, "#0E161E", 0)
    a:shape(circle(x0 + 120, y0 + ch / 2, 300), C.wifi, 0xA8, "\\blur80\\clip(" .. d .. ")")
    a:shape(circle(x0 + cw, y0 + ch, 260), C.violet, 0xC0, "\\blur80\\clip(" .. d .. ")")
    local icx, icy = x0 + 120, y0 + ch / 2
    a:shape(circle(icx, icy, 70), C.wifi, 0xC8)
    icon(a, "wifi", icx, icy, 78, C.white, 0)
    local tx = x0 + 230
    local maxw = x0 + cw - tx - 32
    if R.url then
        a:text(tx, y0 + 52, "Откройте в браузере на Mac или ПК:", 20, C.text2)
        a:text(tx, y0 + 104, fit(R.url, 48, maxw), 48, C.text, { bold = true })
        if R.host then a:text(tx, y0 + 152, fit("или  " .. R.host, 20, maxw), 20, C.wifi, { bold = true }) end
        a:text(tx, y0 + 198, "Компьютер и Steam Deck должны быть в одной Wi-Fi сети", 17, C.text2, { alpha = 0x40 })
        a:text(tx, y0 + 226, fit("Файлы сохраняются в ~/Videos/Deck Player"
            .. (R.free and ("  ·  свободно " .. fmt_size(R.free)) or ""), 17, maxw), 17, C.text2, { alpha = 0x40 })
    elseif R.running then
        draw_spinner(a, tx + 24, y0 + ch / 2)
        a:text(tx + 64, y0 + ch / 2, "Включаю приём…", 26, C.text, { bold = true })
    else
        a:text(tx, y0 + ch / 2 - 22, R.error and "Не удалось включить приём" or "Приём выключен", 32, C.text, { bold = true })
        a:text(tx, y0 + ch / 2 + 22, fit(R.error or "Нажмите Y, чтобы включить", 19, maxw), 19, C.text2)
    end

    local y = y0 + ch + 44
    if R.current then
        local c = R.current
        local frac = c.total > 0 and clamp(c.done / c.total, 0, 1) or 0
        a:text(48, y, "ПРИНИМАЮ", 14, C.wifi, { bold = true, sp = 1.5 })
        a:text(48, y + 34, fit(c.name, 24, W - 96 - 260), 24, C.text, { bold = true })
        a:text(W - 48, y + 34, string.format("%d%%  ·  %s/с", math.floor(frac * 100), fmt_size(c.speed)), 19, C.text2,
            { an = 6, bold = true })
        a:shape(rrect(48, y + 60, W - 96, 8, 4), C.white, 0xD8)
        a:shape(rrect(48, y + 60, math.max(8, (W - 96) * frac), 8, 4), C.wifi, 0)
        a:text(48, y + 88, fmt_size(c.done) .. " из " .. fmt_size(c.total), 16, C.muted)
        y = y + 128
    elseif R.url then
        draw_spinner(a, 66, y + 4)
        a:text(100, y + 4, "Ожидание файлов…", 20, C.text2, { bold = true })
        y = y + 52
    end
    if #R.recent > 0 then
        a:text(48, y, "ПОЛУЧЕНО", 14, C.muted, { bold = true, sp = 1.5 })
        y = y + 36
        local rows = math.max(0, math.floor((H - FOOT_H - 12 - y) / 38) + 1)
        for i = 1, math.min(rows, #R.recent) do
            local r = R.recent[i]
            a:shape(circle(60, y, 11), C.ok, 0xB0)
            icon(a, "check", 60, y, 13, C.ok, 0)
            a:text(84, y, fit(r.name, 19, W - 96 - 220), 19, C.text2)
            a:text(W - 48, y, fmt_size(r.size), 17, C.muted, { an = 6 })
            y = y + 38
        end
    end

    draw_hints(a, 48, H - FOOT_H / 2, {
        { "A", "Открыть принятые", function() B.open_received() end },
        { "Y", R.running and "Выключить приём" or "Включить приём", toggle_receiver },
        { "B", "Назад", close_wifi },
    })
end

render_browser = function(a)
    if B.screen == "wifi" then render_wifi(a); return end
    local items = B.items
    local focus = items[B.cursor]
    local amb = ambient_for(focus)
    draw_bg(a, amb)

    if B.path then
        draw_header(a)
        local foot = {
            { "B", "Назад", browser_back },
            { "Y", "Сорт.: " .. SORTS[state.sort], function() state.sort = state.sort % #SORTS + 1; reload_keep_focus() end },
            { "VIEW", "Все файлы: " .. (state.show_all and "вкл" or "выкл"), function()
                state.show_all = not state.show_all; reload_keep_focus()
            end },
        }
        if B.error then
            draw_empty(a, "other", "Не удалось открыть папку", tostring(B.error))
            draw_footer(a, foot)
            return
        elseif #items == 0 then
            draw_empty(a, "dir", "Здесь нет медиафайлов",
                state.show_all and "Папка пуста" or "Нажмите View, чтобы показать все файлы")
            draw_footer(a, foot)
            return
        end
        draw_hero(a, focus)
        draw_footer(a, foot)
    else
        draw_home_header(a)
        draw_footer(a, {
            { "A", "Открыть", activate },
            { "B", "Выход", browser_back },
        })
    end

    local L = compute_layout()
    ensure_visible(L)
    local s, vh = B.scroll, L.bottom - L.top
    local function visible(y, h) return y >= s - 1 and y + h <= s + vh + 1 end
    for _, lb in ipairs(L.labels) do
        if visible(lb.y, 30) then a:text(48, L.top + lb.y - s + 14, lb.text, 21, C.text, { bold = true }) end
    end
    for _, nt in ipairs(L.notes) do
        if visible(nt.y, nt.h) then
            local y = L.top + nt.y - s
            local d = rrect(48, y, W - 96, nt.h, 16)
            a:shape(d, "#141B26", 0)
            a:shape(circle(140, y + nt.h, 260), C.accent, 0xB0, "\\blur60\\clip(" .. d .. ")")
            icon(a, "drive", 88, y + nt.h / 2, 30, C.accent, 0)
            a:text(122, y + nt.h / 2 - 11, "Флешка не найдена", 19, C.text, { bold = true })
            a:text(122, y + nt.h / 2 + 13, "Вставьте USB-накопитель или microSD: он появится здесь сам", 15, C.text2)
        end
    end
    local slot = 1
    for i, it in ipairs(items) do
        local c = L.cells[i]
        if c and visible(c.y, c.h) then
            local y = L.top + c.y - s
            if B.path or it.cont then
                slot = slot + 1
                draw_card(a, it, i, c.x, y, c.w, i == B.cursor, slot, amb)
            else
                draw_tile(a, it, i, c.x, y, c.w, c.h, i == B.cursor, amb)
            end
        end
    end
    -- индикатор прокрутки
    if L.height > vh + 1 then
        local sx = W - 26
        a:shape(rrect(sx, L.top, 4, vh, 2), C.white, 0xE8)
        local th = math.max(28, vh * vh / L.height)
        local ty = L.top + (vh - th) * s / math.max(1, L.height - vh)
        a:shape(rrect(sx, ty, 4, th, 2), C.text, 0x60)
    end
end

end -- рендер браузера

---------------------------------------------------------------------------
-- Рендер: плеер
---------------------------------------------------------------------------

local render_player
do
local function meta(key)
    local m = mp.get_property_native("metadata") or {}
    for k, v in pairs(m) do
        if k:lower() == key then return v end
    end
end

local function player_title()
    local p = cur.path or mp.get_property("path") or ""
    local t = mp.get_property("media-title")
    if cur.kind == "audio" then return meta("title") or (basename(p):gsub("%.[^%.]+$", "")) end
    if not t or t == "" or t == basename(p) then t = basename(p):gsub("%.[^%.]+$", "") end
    return t
end

local function draw_progress(a, y, pos, dur, col)
    col = col or C.accent
    local x1, x2 = 48, W - 48
    local w = x2 - x1
    a:shape(rrect(x1, y - 4, w, 8, 4), C.white, 0xB8)
    local frac = (dur and dur > 0 and pos) and clamp(pos / dur, 0, 1) or 0
    local cache = mp.get_property_number("demuxer-cache-time")
    if cache and dur and dur > 0 and pos then
        local cf = clamp(cache / dur, frac, 1)
        a:shape(rrect(x1, y - 4, w * cf, 8, 4), C.white, 0x98)
    end
    if frac > 0 then
        a:shape(rrect(x1, y - 4, math.max(8, w * frac), 8, 4), col, 0x60, "\\blur6")
        a:shape(rrect(x1, y - 4, math.max(8, w * frac), 8, 4), col, 0)
    end
    -- главы
    for _, ch in ipairs(mp.get_property_native("chapter-list") or {}) do
        if dur and dur > 0 and ch.time and ch.time > 0 then
            a:shape(rrect(x1 + w * ch.time / dur - 1.5, y - 4, 3, 8, 0), C.dark, 0x50)
        end
    end
    a:shape(circle(x1 + w * frac, y, 14), col, 0x80, "\\blur5")
    a:shape(circle(x1 + w * frac, y, 9), C.white, 0)
    if dur and dur > 0 then
        add_hit(x1 - 10, y - 24, x2 + 10, y + 24, function(mx)
            local f = clamp((mx - x1) / w, 0, 1)
            mp.command_native({ "seek", tostring(f * 100), "absolute-percent" })
            show_osd(3)
        end)
    end
    a:text(x1, y + 30, fmt_time(pos) .. (dur and ("  /  " .. fmt_time(dur)) or ""), 20, C.text,
        { bold = true, bord = 1.2, bord_alpha = 0xA0 })
    if dur and pos then
        a:text(x2, y + 30, "−" .. fmt_time(dur - pos), 20, C.text2, { an = 6, bold = true, bord = 1.2, bord_alpha = 0xA0 })
    end
end

local function playlist_label()
    local count = mp.get_property_number("playlist-count", 0)
    local pos = mp.get_property_number("playlist-pos", 0)
    if count > 1 then return (pos + 1) .. " из " .. count end
    return nil
end

local function next_path()
    local pos = mp.get_property_number("playlist-pos", -1)
    local count = mp.get_property_number("playlist-count", 0)
    if pos < 0 or pos + 1 >= count then return nil end
    return mp.get_property("playlist/" .. (pos + 1) .. "/filename")
end

-- Сколько секунд до конца, если пора показать карточку «Далее»
upnext_left = function()
    local dur, pos = cur.dur, cur.pos
    if cur.kind ~= "video" or cur.loading or not dur or not pos or dur < 90 then return nil end
    local left = dur - pos
    if left > 30 or left < 0 or not next_path() then return nil end
    return left
end

local function draw_upnext(a, left)
    local np = next_path()
    if not np then return end
    local cw, ch = 430, 104
    local x, y = W - 48 - cw, H - 150 - ch
    a:shape(rrect(x, y, cw, ch, 18), C.dark, 0x30, "\\blur12")
    a:shape(rrect(x, y, cw, ch, 18), "#121821", 0x14)
    local tw, th = 160, 90
    local tx, ty = x + 7, y + 7
    a:shape(rrect(tx, ty, tw, th, 12), C.video, 0xC8)
    icon(a, "video", tx + tw / 2, ty + th / 2, 30, C.video, 0)
    local src = file_src(np)
    if src then
        local file, st, pw, ph = thumb_file(src, tw, th, "card12", true, true)
        if st == "ready" then thumb_show(1, file, tx, ty, pw, ph) end
    end
    local lx = tx + tw + 16
    local lw = x + cw - lx - 14
    a:text(lx, y + 26, "ДАЛЕЕ  ·  ЧЕРЕЗ " .. math.ceil(left) .. " С", 13, C.accent, { bold = true, sp = 1.2 })
    a:text(lx, y + 53, fit((basename(np):gsub("%.[^%.]+$", "")), 19, lw), 19, C.text, { bold = true })
    local bw = draw_button(a, lx, y + 82, "RB")
    a:text(lx + bw + 8, y + 82, "Включить сейчас", 15, C.text2)
    add_hit(x, y, x + cw, y + ch, function() playlist_step(1) end)
end

local function draw_volume(a)
    if now() > vol_until then return end
    local v = mp.get_property_number("volume", 0)
    local vmax = mp.get_property_number("volume-max", 150)
    local x, y, w, h = W - 96, H / 2 - 130, 48, 232
    a:shape(rrect(x, y, w, h, 24), C.dark, 0x30, "\\blur8")
    a:shape(rrect(x, y, w, h, 24), "#121821", 0x14)
    local ix, iy, iw, ih = x + 16, y + 18, 16, h - 74
    a:shape(rrect(ix, iy, iw, ih, 8), C.white, 0xC8)
    if v > 0 then
        local fh = math.max(iw, ih * clamp(v / vmax, 0, 1))
        a:shape(rrect(ix, iy + ih - fh, iw, fh, 8), v > 100 and C.sd or C.accent, 0)
    end
    local my = iy + ih * (1 - 100 / vmax)
    a:shape(rrect(ix - 5, my - 1, iw + 10, 2, 1), C.white, 0x50)
    a:text(x + w / 2, y + h - 38, tostring(round(v)), 18, C.text, { an = 5, bold = true })
    a:text(x + w / 2, y + h - 18, "%", 13, C.muted, { an = 5, bold = true })
end

local function draw_seek_fx(a)
    local age = now() - seek_fx.t
    if age > 0.9 or seek_fx.total == 0 or cur.kind == "image" then return end
    local fwd = seek_fx.total > 0
    local cx, cy = fwd and W * 0.8 or W * 0.2, H / 2
    a:shape(circle(cx, cy, 72), C.dark, 0x58, "\\blur10")
    a:shape(circle(cx, cy, 72), C.white, 0xE6)
    for k = 0, 1 do
        local ox = (fwd and 1 or -1) * (k * 20 - 10)
        icon(a, fwd and "chevron" or "chevron_l", cx + ox, cy - 14, 26, C.white, k == 0 and 0x60 or 0)
    end
    local sec = math.abs(seek_fx.total)
    local label = (fwd and "+" or "−") .. (sec >= 60 and fmt_time(sec) or (sec .. " с"))
    a:text(cx, cy + 26, label, 21, C.text, { an = 5, bold = true })
end

local function draw_info(a)
    local lines = {}
    local function add(k, v) if v and v ~= "" then lines[#lines + 1] = { k, tostring(v) } end end
    add("Файл", cur.path and basename(cur.path))
    local vw, vh = mp.get_property_number("video-params/w"), mp.get_property_number("video-params/h")
    local vcodec = mp.get_property("video-codec")
    if vw and vh and cur.kind ~= "audio" then
        local fps = mp.get_property_number("container-fps")
        add("Видео", string.format("%s · %d×%d%s", (vcodec or ""):match("^[^%s]+") or "", vw, vh,
            fps and string.format(" · %.3g fps", fps) or ""))
        local hw = mp.get_property("hwdec-current")
        add("Декодер", (hw and hw ~= "no" and hw ~= "") and ("аппаратный (" .. hw .. ")") or "программный")
    end
    local at = mp.get_property_native("current-tracks/audio")
    if at then add("Аудио", track_desc(at)) end
    local st = mp.get_property_native("current-tracks/sub")
    if cur.kind ~= "audio" then add("Субтитры", st and track_desc(st) or "выкл") end
    local vb, ab = mp.get_property_number("video-bitrate"), mp.get_property_number("audio-bitrate")
    if cur.kind == "audio" then vb = nil end
    if vb or ab then
        add("Битрейт", string.format("%s%s", vb and (round(vb / 1000) .. " кбит/с видео") or "",
            ab and ((vb and " · " or "") .. round(ab / 1000) .. " кбит/с аудио") or ""))
    end
    add("Размер", fmt_size(mp.get_property_number("file-size")))
    add("Скорость", string.format("%.2g×", mp.get_property_number("speed", 1)))

    local pw = 540
    local px, py = W - 48 - pw, 104
    local ph = 70 + #lines * 34
    a:shape(rrect(px, py, pw, ph, 22), C.dark, 0x30, "\\blur10")
    local d = rrect(px, py, pw, ph, 22)
    a:shape(d, "#121821", 0x0C)
    a:shape(circle(px + pw, py, 200), C.accent, 0xC8, "\\blur60\\clip(" .. d .. ")")
    a:text(px + 26, py + 34, "Информация", 22, C.text, { bold = true })
    for i, l in ipairs(lines) do
        local ly = py + 44 + i * 34
        a:text(px + 26, ly, l[1], 17, C.muted)
        a:text(px + 142, ly, fit(l[2], 17, pw - 168), 17, C.text2, { bold = true })
    end
end

-- Экран музыки: обложку и размытый фон собирает vf (art_vf), здесь — текст
local music_amb = nil
local function render_music(a, paused)
    local ax, ay, S = art_rect()
    local amb = C.audio
    if cur.src then
        local file, st, pw, ph = thumb_file(cur.src, 64, 64, "plain", true)
        if st == "ready" then amb = thumb_color(file, pw, ph) or C.audio end
    end
    music_amb = amb
    if not cur.has_cover then
        draw_bg(a, amb)
        a:shape(rrect(ax - 4, ay + 18, S + 8, S + 8, 32), C.dark, 0x50, "\\blur26")
        local d = rrect(ax, ay, S, S, 28)
        a:shape(d, "#141C24", 0)
        a:shape(circle(ax + S * 0.85, ay + S * 0.1, S * 0.75), amb, 0x88, "\\blur70\\clip(" .. d .. ")")
        a:shape(circle(ax + S * 0.05, ay + S * 1.05, S * 0.6), C.violet, 0x98, "\\blur70\\clip(" .. d .. ")")
        icon(a, "audio", ax + S / 2, ay + S / 2, S * 0.36, C.white, 0x20)
    else
        a:shape(rrect(ax - 6, ay + 16, S + 12, S + 10, 34), C.dark, 0x40,
            "\\blur24\\iclip(" .. rrect(ax, ay, S, S, 24) .. ")")
        -- затемнение справа под текстом
        a:shape(rrect(W * 0.42, -100, W, H + 200, 0), C.dark, 0xA0, "\\blur120")
    end
    local tx = ax + S + 64
    local maxw = W - 48 - tx
    local y = ay + 36
    local pl = playlist_label()
    a:text(tx, y, pl and ("ТРЕК " .. pl:gsub("из", "ИЗ")) or "СЕЙЧАС ИГРАЕТ", 14, C.text2, { bold = true, sp = 1.5 })
    if paused then
        local lw = text_width(pl and ("ТРЕК " .. pl) or "СЕЙЧАС ИГРАЕТ", 14) * 1.12 + 40
        a:shape(rrect(tx + lw, y - 14, 92, 28, 14), C.white, 0)
        a:text(tx + lw + 46, y + 1, "ПАУЗА", 13, C.bg, { an = 5, bold = true, sp = 1 })
    end
    y = y + 54
    for _, line in ipairs(wrap2(player_title(), 42, maxw)) do
        a:text(tx, y, line, 42, C.text, { bold = true })
        y = y + 52
    end
    local artist = meta("artist") or meta("album_artist")
    if artist then
        a:text(tx, y + 4, fit(artist, 26, maxw), 26, cur.has_cover and C.text or amb, { bold = true, alpha = cur.has_cover and 0x20 or 0 })
        y = y + 42
    end
    local album = meta("album")
    if album then
        local date = meta("date")
        a:text(tx, y + 4, fit(album .. (date and (" · " .. date:sub(1, 4)) or ""), 21, maxw), 21, C.text2)
        y = y + 36
    end
    local at = mp.get_property_native("current-tracks/audio")
    if at then
        local sr = mp.get_property_number("audio-params/samplerate")
        local fmt = track_desc(at) .. (sr and (" · " .. (string.format("%.1f", sr / 1000):gsub("%.0$", ""):gsub("%.", ",")) .. " кГц") or "")
        local fw = text_width(fmt, 14) + 24
        a:shape(rrect(tx, y + 22 - 14, math.min(fw, maxw), 28, 8), C.white, 0xD8)
        a:text(tx + 12, y + 23, fit(fmt, 14, maxw - 24), 14, C.text2, { bold = true })
    end
    local np = next_path()
    if np then
        local ny = ay + S - 18
        a:text(tx, ny - 26, "ДАЛЕЕ", 13, C.muted, { bold = true, sp = 1.5 })
        a:text(tx, ny, fit((basename(np):gsub("%.[^%.]+$", "")), 19, maxw), 19, C.text2, { bold = true })
    end
end

render_player = function(a)
    local paused = mp.get_property_bool("pause")
    local pos = cur.pos
    local dur = mp.get_property_number("duration") or cur.dur
    local t = now()
    local is_audio = cur.kind == "audio"
    local is_image = cur.kind == "image"
    local visible = paused or t < osd_until or is_audio or cur.loading or info_open

    if cur.loading and not is_audio then
        draw_bg(a)
        draw_spinner(a, W / 2, H / 2 - 20)
        a:text(W / 2, H / 2 + 40, "Загрузка…", 20, C.muted, { an = 5, bold = true })
        draw_toast(a, 120)
        return
    end

    if is_audio then render_music(a, paused) end

    local left = upnext_left()
    if not visible then
        if left then draw_upnext(a, left) end
        draw_seek_fx(a)
        draw_volume(a)
        draw_toast(a, 64)
        return
    end

    -- верхняя и нижняя «шторки»-градиенты
    if not is_audio then
        a:shape(rrect(-200, -260, W + 400, 380, 0), C.dark, 0x40, "\\blur60")
        a:shape(rrect(-200, H - 170, W + 400, 420, 0), C.dark, 0x28, "\\blur60")
    end

    if not is_audio then
        local pl = playlist_label()
        local sub = {}
        if is_image then sub[#sub + 1] = slideshow_timer and "СЛАЙД-ШОУ" or "ФОТО" end
        if pl then sub[#sub + 1] = upper(pl) end
        if cur.path then
            local parent = cur.path:match("([^/]+)/[^/]+$")
            if parent then sub[#sub + 1] = upper(parent) end
        end
        a:text(48, 40, fit(table.concat(sub, "  ·  "), 14, W - 320), 14, C.text2,
            { bold = true, sp = 1.2, bord = 1, bord_alpha = 0xA0 })
        a:text(48, 74, fit(player_title(), 30, W - 320), 30, C.text, { bold = true, bord = 1.2, bord_alpha = 0xA0 })
    end
    draw_status(a, 46)

    if paused and not is_audio and not is_image then
        a:shape(circle(W / 2, H / 2, 66), C.dark, 0x50, "\\blur6")
        a:shape(circle(W / 2, H / 2, 66), C.white, 0xE4)
        icon(a, "pause", W / 2, H / 2, 50, C.white, 0)
    end

    local hy = H - 34
    if is_image then
        draw_hints(a, 48, hy, {
            { "LR", "Листать" },
            { "A", slideshow_timer and "Стоп" or "Слайд-шоу", toggle_slideshow },
            { "UD", "Зум" },
            { "B", "Назад", player_back },
        })
    else
        draw_progress(a, H - 104, pos, dur, is_audio and music_amb or nil)
        draw_hints(a, 48, hy, {
            { "A", paused and "Играть" or "Пауза", toggle_pause },
            { "LR", "±" .. o.seek_small .. " с" },
            { "LT", "" }, { "RT", "±1 мин" },
            { "LB", "" }, { "RB", is_audio and "Трек" or "Файл" },
            { "X", "Аудио", function() cycle_track("audio", "aid", "Аудио") end },
            { "Y", "Субтитры", function() cycle_track("sub", "sid", "Субтитры") end },
            { "B", "Назад", player_back },
        })
        a:text(W - 48, hy, "Громкость " .. round(mp.get_property_number("volume", 100)) .. "%", 17, C.muted,
            { an = 6, bold = true, bord = 1, bord_alpha = 0xA0 })
    end

    if left then draw_upnext(a, left) end
    draw_seek_fx(a)
    draw_volume(a)
    if info_open then draw_info(a) end
    draw_toast(a, 132)
end

end -- рендер плеера

---------------------------------------------------------------------------
-- Читалка: EPUB, FB2, TXT. Текст готовит deck-book.py (блоки и оглавление),
-- здесь — перенос строк по реальной ширине шрифта, страницы, темы, оглавление.
---------------------------------------------------------------------------

-- отдельная функция, а не do-блок: у главного чанка LuaJIT лимит в 200 локальных
;(function()
local render_reader
local THEMES = {
    { name = "Ночь", bg = "#16181D", text = "#D8D3C6", muted = "#737881", accent = "#E0A867", panel = "#20232A" },
    { name = "Сепия", bg = "#F1E6CF", text = "#3B2F22", muted = "#8E7C63", accent = "#A2672A", panel = "#E4D6B8" },
    { name = "День", bg = "#F7F7F4", text = "#1D2025", muted = "#868C95", accent = "#2F6FDE", panel = "#E8E8E3" },
    { name = "Чёрная", bg = "#000000", text = "#A6A6A6", muted = "#555555", accent = "#C9A06A", panel = "#121212" },
}
local SIZE_MIN, SIZE_MAX = 18, 40
local RD = { path = nil, pages = {} }

local function rs()
    local r = state.reader
    r.size = clamp(tonumber(r.size) or 24, SIZE_MIN, SIZE_MAX)
    r.theme = clamp(tonumber(r.theme) or 1, 1, #THEMES)
    return r
end
local function theme() return THEMES[rs().theme] end

-- Ширина символов: меряем настоящим шрифтом через libass (compute_bounds);
-- если mpv так не умеет — берём приблизительную таблицу из char_w
local meas = mp.create_osd_overlay("ass-events")
meas.hidden, meas.compute_bounds = true, true
meas.res_x, meas.res_y = 1000, 1000
local cw_cache, cw_base, can_measure = { [false] = {}, [true] = {} }, {}, true

local function measure(s, bold)
    meas.data = string.format("{\\an7\\pos(0,0)\\fn%s\\fs40\\b%d\\q2\\bord0\\shad0}%s", o.font, bold and 1 or 0, esc(s))
    local ok, r = pcall(function() return meas:update() end)
    if ok and type(r) == "table" and r.x0 and r.x1 then return r.x1 - r.x0 end
end

local function cwidth(c, bold)
    local t = cw_cache[bold]
    local v = t[c]
    if v then return v end
    if can_measure then
        local base = cw_base[bold]
        if not base then
            base = measure("||", bold)
            if not base then can_measure = false end
            cw_base[bold] = base
        end
        local full = base and measure("|" .. c:rep(10) .. "|", bold)
        if full then v = (full - base) / 400 end
    end
    if not v or v <= 0 or v > 2 then v = char_w(c) * (bold and 1.05 or 1) end
    t[c] = v
    return v
end

local function geom()
    local fs = rs().size
    local pw = math.min(W - 180, round(fs * 30))
    return { fs = fs, lh = round(fs * 1.5), pw = pw, x = round((W - pw) / 2), top = 92, bottom = H - 86 }
end

-- k — размер относительно основного, gap/after — отступы в строках, ind/left — в em
local STY = {
    p = { k = 1, ind = 1.5 },
    q = { k = 0.94, italic = true, left = 1.6, gap = 0.45, after = 0.45 },
    h1 = { k = 1.45, bold = true, center = true, gap = 1.5, after = 0.8 },
    h2 = { k = 1.25, bold = true, center = true, gap = 1.3, after = 0.6 },
    h3 = { k = 1.08, bold = true, center = true, gap = 1.0, after = 0.45 },
}

local function wrap_block(kind, text, bi, G, out)
    local st = STY[kind] or STY.p
    local size = round(G.fs * st.k)
    local bold, italic = st.bold == true, st.italic == true
    local lh = bold and round(size * 1.28) or round(size * 1.5)
    local left = (st.left or 0) * G.fs
    local avail = G.pw - left * 2
    local ind = (st.ind or 0) * G.fs
    local sp = cwidth(" ", bold) * size
    local line, lw, wstart, wi, first = {}, 0, 1, 0, true
    local start_n = #out + 1
    local function emit()
        out[#out + 1] = { t = table.concat(line, " "), s = size, b = bold, i = italic, x = left + (first and ind or 0),
            c = st.center, h = lh, lh = lh, gap = first and (st.gap or 0) * G.lh or 0, blk = bi, w = wstart,
            head = bold, first = first }
        first, line, lw = false, {}, 0
    end
    for word in text:gmatch("%S+") do
        wi = wi + 1
        local ww = 0
        for c in utf8_iter(word) do ww = ww + cwidth(c, bold) end
        ww = ww * size
        local lim = avail - (first and ind or 0)
        if #line > 0 and lw + sp + ww > lim then emit(); lim = avail end
        if #line == 0 then wstart = wi end
        if ww > lim then
            -- очень длинное «слово» (ссылка, ряд символов): режем по буквам
            local piece, pw = {}, 0
            for c in utf8_iter(word) do
                local w1 = cwidth(c, bold) * size
                if pw + w1 > lim and #piece > 0 then
                    line = { table.concat(piece) }; emit(); lim = avail
                    piece, pw = {}, 0
                end
                piece[#piece + 1] = c; pw = pw + w1
            end
            line, lw = { table.concat(piece) }, pw
        else
            line[#line + 1] = word
            lw = lw + (#line > 1 and sp or 0) + ww
        end
    end
    if #line > 0 then emit() end
    if #out >= start_n and st.after then out[#out].h = out[#out].h + st.after * G.lh end
    return wi
end

local function page_of(b, w)
    local best = 1
    for p, pg in ipairs(RD.pages) do
        local l = RD.lines[pg.first]
        if l.blk < b or (l.blk == b and l.w <= w) then best = p else break end
    end
    return best
end

local function anchor_of(p)
    local pg = RD.pages[p]
    if not pg then return nil end
    local l = RD.lines[pg.first]
    return { b = l.blk, w = l.w }
end

local function layout()
    local G = geom()
    local key = G.fs .. "|" .. G.pw .. "|" .. H
    if RD.key == key or not RD.blocks then return G end
    local t0 = now()
    if RD.page and RD.page > 0 and RD.pages[RD.page] then RD.anchor = anchor_of(RD.page) end
    local lines, words = {}, 0
    for bi, blk in ipairs(RD.blocks) do
        local kind, text = blk[1], blk[2]
        if kind == "pb" then lines[#lines + 1] = { pb = true, blk = bi, w = 0 }
        elseif type(text) == "string" and text ~= "" then words = words + wrap_block(kind, text, bi, G, lines) end
    end
    local avail = G.bottom - G.top
    -- заголовок не остаётся внизу страницы один: тянет за собой пару строк текста
    for i, l in ipairs(lines) do
        if l.head and l.first then
            local h, j = l.h, i + 1
            while lines[j] and not lines[j].pb and lines[j].blk == l.blk do h = h + lines[j].h; j = j + 1 end
            local n = 0
            while n < 2 and lines[j] and not lines[j].pb and not lines[j].head do
                h = h + lines[j].h + lines[j].gap; j = j + 1; n = n + 1
            end
            l.keep = math.min(h, avail)
        end
    end
    local pages, pg, y = {}, nil, 0
    for i, l in ipairs(lines) do
        if l.pb then
            pg = nil
        else
            local gap = pg and l.gap or 0
            local need = gap + math.max(l.h, l.keep or 0)
            if pg and y + need > avail + 0.5 then pg = nil; gap = 0 end
            if not pg then pg = { first = i, last = i }; pages[#pages + 1] = pg; y = 0 end
            l.py = y + gap
            y = y + gap + l.h
            pg.last = i
        end
    end
    RD.lines, RD.pages, RD.key, RD.words = lines, pages, key, words
    -- страница каждого блока и каждой главы оглавления
    local bpage = {}
    for p, g in ipairs(pages) do
        for i = g.first, g.last do
            local b = lines[i].blk
            if not bpage[b] then bpage[b] = p end
        end
    end
    local nxt = #pages
    for b = #RD.blocks, 1, -1 do
        if bpage[b] then nxt = bpage[b] else bpage[b] = nxt end
    end
    RD.tocp = {}
    for i, t in ipairs(RD.toc) do RD.tocp[i] = bpage[(tonumber(t[2]) or 0) + 1] or 1 end
    if RD.anchor then RD.page = page_of(RD.anchor.b, RD.anchor.w) end
    RD.page = clamp(RD.page or 0, 0, #pages)
    msg.verbose(string.format("читалка: %d страниц, вёрстка %.0f мс", #pages, (now() - t0) * 1000))
    return G
end

local function chapter_idx(p)
    local idx
    for i, tp in ipairs(RD.tocp or {}) do
        if tp <= p then idx = i else break end
    end
    return idx
end

local save_timer
local function remember()
    local n = #RD.pages
    if not RD.path or n == 0 then return end
    local a = anchor_of(RD.page)
    local prev = state.books[RD.path]
    if RD.page == 0 and not (type(prev) == "table" and prev.b) then return end
    state.books[RD.path] = { b = a and a.b or 1, w = a and a.w or 0, pct = RD.page / n, t = os.time(),
        done = RD.page >= n or nil }
    RD.anchor = a
    if save_timer then save_timer:kill() end
    save_timer = mp.add_timeout(1.5, save_state)
end

local function turn(d)
    local n = #RD.pages
    if RD.loading or n == 0 then return end
    local p = clamp(RD.page + d, 0, n)
    if p == RD.page then
        if d > 0 then toast("Это последняя страница", 1.5) end
        return
    end
    RD.page = p
    remember()
    request_render()
end

local function chapter_jump(d)
    if RD.loading or #RD.pages == 0 then return end
    local tp = RD.tocp or {}
    if #tp == 0 then turn(d * 10); return end
    local target
    if d > 0 then
        for _, p in ipairs(tp) do if p > RD.page then target = p; break end end
        target = target or #RD.pages
    else
        for _, p in ipairs(tp) do if p < RD.page then target = p end end
        target = target or 0
    end
    RD.page = target
    remember()
    request_render()
end

local function set_size(d)
    local r = rs()
    local ns = clamp(r.size + d, SIZE_MIN, SIZE_MAX)
    if ns == r.size then return end
    if RD.page > 0 then RD.anchor = anchor_of(RD.page) end
    r.size = ns
    RD.key = nil
    save_state()
    toast("Размер текста: " .. ns, 1.2)
    request_render()
end

local function cycle_theme()
    local r = rs()
    r.theme = r.theme % #THEMES + 1
    save_state()
    toast("Тема: " .. THEMES[r.theme].name, 1.2)
    request_render()
end

local reader_bindings, toc_bindings

local function close_reader()
    remember()
    if save_timer then save_timer:kill(); save_timer = nil end
    save_state()
    local path = RD.path
    RD = { path = nil, pages = {} }
    thumbs_clear()
    enter_browser(path)
end

local function open_toc()
    if not RD.toc or #RD.toc == 0 then toast("В этой книге нет оглавления", 1.8); return end
    RD.toc_open = true
    RD.toc_cur = chapter_idx(RD.page) or 1
    set_bindings(toc_bindings())
    request_render()
end

local function close_toc()
    RD.toc_open = false
    set_bindings(reader_bindings())
    request_render()
end

local function toc_go(i)
    i = i or RD.toc_cur
    if RD.tocp and RD.tocp[i] then RD.page = RD.tocp[i]; remember() end
    close_toc()
end

local function reader_click()
    if handle_hits() then return end
    local x = mouse_virtual()
    if not x then return end
    turn(x < W * 0.35 and -1 or 1)
end

reader_bindings = function()
    return {
        { K.right, function() turn(1) end, true },
        { K.left, function() turn(-1) end, true },
        { K.rt, function() turn(1) end, true },
        { K.lt, function() turn(-1) end, true },
        { K.ok, function() turn(1) end, true },
        { K.space, function() turn(1) end, true },
        { K.rb, function() chapter_jump(1) end },
        { K.lb, function() chapter_jump(-1) end },
        { K.up, function() set_size(2) end },
        { K.down, function() set_size(-2) end },
        { K.y, cycle_theme },
        { K.x, open_toc },
        { K.back, close_reader },
        { K.quit, function() remember(); save_state(); mp.command("quit") end },
        { { "MBTN_LEFT" }, reader_click },
        { { "WHEEL_UP" }, function() turn(-1) end },
        { { "WHEEL_DOWN" }, function() turn(1) end },
    }
end

toc_bindings = function()
    local function mv(d)
        RD.toc_cur = clamp(RD.toc_cur + d, 1, #RD.toc)
        request_render()
    end
    return {
        { K.up, function() mv(-1) end, true },
        { K.down, function() mv(1) end, true },
        { K.lb, function() mv(-8) end, true },
        { K.rb, function() mv(8) end, true },
        { K.ok, function() toc_go() end },
        { K.back, close_toc },
        { K.x, close_toc },
        { K.left, close_toc },
        { K.quit, function() remember(); save_state(); mp.command("quit") end },
        { { "MBTN_LEFT" }, function() if not handle_hits() then close_toc() end end },
        { { "WHEEL_UP" }, function() mv(-1) end },
        { { "WHEEL_DOWN" }, function() mv(1) end },
    }
end

local function load_text(file)
    local f = io.open(file, "r")
    if not f then return false end
    local data = utils.parse_json(f:read("*a") or "")
    f:close()
    if type(data) ~= "table" or type(data.blocks) ~= "table" or #data.blocks == 0 then return false end
    RD.blocks = data.blocks
    RD.toc = type(data.toc) == "table" and data.toc or {}
    RD.title = data.title or RD.title
    RD.author = data.author
    RD.annotation = data.annotation
    RD.cover = data.cover
    RD.loading, RD.key = false, nil
    if not RD.anchor then RD.page = 0 end
    return true
end

Book.open = function(path)
    local src = file_src(path)
    if not src then toast("Файл недоступен", 2); return end
    local _, ext, title = name_kind(basename(path))
    RD = { path = path, src = { path = path, kind = "book", size = src.size, mtime = src.mtime, title = title },
        mkey = src_key(src), ext = ext, title = title, loading = true, page = 0, pages = {}, toc = {} }
    local bk = state.books[path]
    if type(bk) == "table" and bk.b and not bk.done then RD.anchor = { b = bk.b, w = bk.w or 0 } end
    mode = "reader"
    thumbs_clear()
    set_bindings(reader_bindings())
    local file = Book.base(RD.mkey) .. ".text.json"
    if not load_text(file) then
        local script = mp.command_native({ "expand-path", "~~/bin/deck-book.py" })
        local me = RD
        mp.command_native_async({ name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = true,
            args = { o.python, script, "text", path, Book.base(RD.mkey) } }, function(_, res)
            if RD ~= me then return end
            Book.info[RD.mkey] = nil
            if not load_text(file) then
                RD.loading = false
                RD.err = "Не получилось прочитать книгу"
                msg.warn("deck-book: " .. tostring(res and res.stderr))
            end
            request_render()
        end)
    end
    request_render()
end

Book.busy = function() return mode == "reader" and RD.loading end

---------------------------------------------------------------------------

local function fmt_read_time(words)
    local m = math.max(1, round(words / 200))
    if m < 60 then return m .. " мин" end
    local h = math.floor(m / 60)
    return h .. " ч " .. (m % 60) .. " мин"
end

local function draw_title_page(a)
    local G = layout()
    local bi = Book.get(RD.src) or {}
    local title = RD.title or bi.title or ""
    local author = RD.author or bi.author
    local ch = 452
    local cw = round(ch * 0.66)
    local tw = math.min(560, W - cw - 56 - 120)
    local x0 = round((W - cw - 56 - tw) / 2)
    local cy = round((H - ch) / 2) - 18
    local amb = C.book
    local file, st, pw, ph = thumb_file(RD.src, cw, ch, "card10", true, true)
    if st == "ready" then amb = thumb_color(file, pw, ph) or amb end
    draw_bg(a, amb)
    a:shape(circle(x0 + cw / 2, cy + ch / 2, ch * 0.62), amb, 0xB0, "\\blur90")
    Book.gen_cover(a, x0, cy, cw, ch, title, author)
    if st == "ready" then thumb_show(1, file, x0, cy, pw, ph) end
    draw_status(a, 44)

    local x, y = x0 + cw + 56, cy + 34
    local eyebrow = "КНИГА" .. (RD.ext and ("  ·  " .. upper(RD.ext)) or "")
    a:shape(circle(x + 5, y, 5), C.book, 0)
    a:text(x + 18, y, eyebrow, 14, C.book, { bold = true, sp = 1.5 })
    y = y + 50
    for _, l in ipairs(Book.wrap(title, 38, tw, 3)) do
        a:text(x, y, l, 38, C.text, { bold = true })
        y = y + 46
    end
    if author and author ~= "" then
        a:text(x, y + 2, fit(author, 22, tw), 22, C.text2)
        y = y + 40
    end
    local n = #RD.pages
    if n > 0 then
        local meta = n .. " " .. plural(n, "страница", "страницы", "страниц") .. "  ·  ≈ " .. fmt_read_time(RD.words or 0)
        a:text(x, y + 4, meta, 16, C.muted, { bold = true })
        y = y + 40
    end
    if RD.annotation and RD.annotation ~= "" then
        y = y + 6
        for _, l in ipairs(Book.wrap(RD.annotation, 17, tw, 5)) do
            a:text(x, y, l, 17, C.text2, { alpha = 0x30 })
            y = y + 25
        end
    end
    local bk = state.books[RD.path]
    local pct = type(bk) == "table" and not bk.done and bk.pct or nil
    local by = cy + ch - 22
    local label = (pct and pct > 0) and ("Продолжить  ·  " .. math.max(1, round(pct * 100)) .. "%") or "Читать"
    local bx = Book.pill(a, x, by, "A", label, true, function() turn(1) end)
    if #RD.toc > 0 then Book.pill(a, bx + 14, by, "X", "Оглавление", false, open_toc) end
    if pct and pct > 0 then
        a:shape(rrect(x, by - 52, tw, 4, 2), C.white, 0xD0)
        a:shape(rrect(x, by - 52, math.max(4, tw * pct), 4, 2), C.book, 0)
    end
    draw_hints(a, 48, H - 40, {
        { "A", "Читать" }, { "LR", "Листать" }, { "UD", "Размер текста" }, { "Y", "Тема: " .. theme().name },
        { "B", "Назад", close_reader },
    })
end

local function draw_toc(a, T)
    a:shape(rrect(0, 0, W, H, 0), C.dark, 0x70)
    local pw = math.min(520, W - 160)
    local px = W - pw
    a:shape(rrect(px - 30, 0, 30, H, 0), C.dark, 0x90, "\\blur16")
    a:shape(rrect(px, 0, pw, H, 0), T.panel, 0)
    a:text(px + 40, 58, "Оглавление", 26, T.text, { bold = true })
    a:text(px + 40, 90, fit(RD.title or "", 15, pw - 80), 15, T.muted)
    local rowh, top = 50, 128
    local vis = math.floor((H - top - 70) / rowh)
    local n = #RD.toc
    local first = clamp(RD.toc_cur - math.floor(vis / 2), 1, math.max(1, n - vis + 1))
    local curc = chapter_idx(RD.page)
    for i = first, math.min(n, first + vis - 1) do
        local y = top + (i - first) * rowh
        local sel = i == RD.toc_cur
        if sel then a:shape(rrect(px + 20, y, pw - 40, rowh - 6, 12), T.accent, 0x30) end
        local col = sel and T.text or (i == curc and T.accent or T.text)
        if i == curc then a:shape(circle(px + 38, y + (rowh - 6) / 2, 4), T.accent, 0) end
        local pg = RD.tocp and RD.tocp[i] or 1
        local ptxt = tostring(pg)
        a:text(px + 54, y + (rowh - 6) / 2, fit(tostring(RD.toc[i][1] or ""), 18, pw - 150), 18, col,
            { bold = sel or i == curc })
        a:text(px + pw - 40, y + (rowh - 6) / 2, ptxt, 15, sel and T.text or T.muted, { an = 6, bold = sel })
        add_hit(px + 20, y, px + pw - 20, y + rowh - 6, function()
            if RD.toc_cur == i then toc_go(i) else RD.toc_cur = i; request_render() end
        end)
    end
    if n > vis then
        local sh = (H - top - 70)
        local th = math.max(24, sh * vis / n)
        local ty = top + (sh - th) * (first - 1) / math.max(1, n - vis)
        a:shape(rrect(W - 12, ty, 4, th, 2), T.muted, 0x60)
    end
    a:shape(rrect(px, H - 64, pw, 64, 0), T.panel, 0)
    -- подсказки в цветах темы (на светлой панели белые кнопки не видны)
    local t1, t2, tb = C.text, C.text2, C.bg
    C.text, C.text2, C.bg = T.text, T.muted, T.panel
    draw_hints(a, px + 40, H - 34, { { "A", "Перейти" }, { "B", "Закрыть", close_toc } })
    C.text, C.text2, C.bg = t1, t2, tb
end

local function draw_page(a)
    local G = layout()
    local T = theme()
    a:shape(rrect(0, 0, W, H, 0), T.bg, 0)
    local pg = RD.pages[RD.page]
    if not pg then return end
    -- шапка: книга слева, глава справа
    local ci = chapter_idx(RD.page)
    local chapter = ci and RD.toc[ci][1] or nil
    local hw = (G.pw - 40) / 2
    a:text(G.x, 46, fit(RD.title or "", 15, chapter and hw or G.pw), 15, T.muted, { bold = true })
    if chapter then a:text(G.x + G.pw, 46, fit(tostring(chapter), 15, hw), 15, T.muted, { an = 6 }) end
    -- текст страницы
    for i = pg.first, pg.last do
        local l = RD.lines[i]
        local y = G.top + l.py + l.lh / 2
        if l.c then
            a:text(G.x + G.pw / 2, y, l.t, l.s, T.text, { an = 5, bold = l.b, italic = l.i })
        else
            a:text(G.x + l.x, y, l.t, l.s, l.i and T.text or T.text, { bold = l.b, italic = l.i, alpha = l.i and 0x18 or 0 })
        end
    end
    -- низ: прогресс по книге, страница, сколько осталось в главе, часы
    local n = #RD.pages
    local fy = H - 50
    a:shape(rrect(G.x, fy - 16, G.pw, 3, 1.5), T.muted, 0xB0)
    if RD.tocp and #RD.tocp <= 40 then
        for _, tp in ipairs(RD.tocp) do
            if tp > 1 then a:shape(rrect(G.x + G.pw * (tp - 1) / n - 1, fy - 18, 2, 7, 1), T.muted, 0x70) end
        end
    end
    a:shape(rrect(G.x, fy - 16, math.max(3, G.pw * RD.page / n), 3, 1.5), T.accent, 0)
    a:text(G.x, fy + 6, RD.page .. " / " .. n, 15, T.muted, { bold = true })
    local left
    if ci and RD.tocp[ci + 1] then left = RD.tocp[ci + 1] - RD.page
    elseif ci then left = n - RD.page + 1 end
    local mid = left and left > 1 and ("До конца главы " .. (left - 1) .. " " .. plural(left - 1, "страница", "страницы", "страниц"))
        or (left and "Последняя страница главы") or (math.floor(RD.page / n * 100) .. "%")
    a:text(G.x + G.pw / 2, fy + 6, mid, 15, T.muted, { an = 5 })
    a:text(G.x + G.pw, fy + 6, os.date("%H:%M"), 15, T.muted, { an = 6, bold = true })
    if RD.toc_open then draw_toc(a, T) end
end

render_reader = function(a)
    if RD.loading or RD.err then
        draw_bg(a, C.book)
        local cy = H / 2 - 30
        if RD.err then
            a:shape(circle(W / 2, cy - 30, 64), C.book, 0xD0)
            icon(a, "book", W / 2, cy - 30, 60, C.book, 0)
            a:text(W / 2, cy + 74, RD.err, 28, C.text, { an = 5, bold = true })
            a:text(W / 2, cy + 112, fit(basename(RD.path or ""), 18, W - 200), 18, C.muted, { an = 5 })
        else
            draw_spinner(a, W / 2, cy)
            a:text(W / 2, cy + 64, "Открываю книгу…", 26, C.text, { an = 5, bold = true })
            a:text(W / 2, cy + 100, fit(RD.title or "", 18, W - 200), 18, C.muted, { an = 5 })
        end
        draw_hints(a, 48, H - 40, { { "B", "Назад", close_reader } })
        return
    end
    layout()
    if RD.page == 0 then
        draw_title_page(a)
        if RD.toc_open then draw_toc(a, theme()) end
    else
        draw_page(a)
    end
end

Book.render = render_reader
end)() -- читалка

---------------------------------------------------------------------------
-- Главный рендер
---------------------------------------------------------------------------

render = function()
    hits = {}
    thumbs.want = {}
    thumbs.queue = {}
    local a = new_ass()
    if mode == "browser" then
        render_browser(a)
        draw_toast(a, H - FOOT_H - 40)
    elseif mode == "reader" then
        Book.render(a)
        draw_toast(a, 50)
    else
        render_player(a)
    end
    overlay.res_x, overlay.res_y = W, H
    overlay.data = table.concat(a.ev, "\n")
    overlay:update()
    thumbs_commit()
    local dump = os.getenv("DECK_PLAYER_DUMP") -- отладка: сохранить кадр интерфейса как .ass
    if dump then
        local f = io.open(dump, "w")
        if f then
            f:write(string.format("[Script Info]\nScriptType: v4.00+\nPlayResX: %d\nPlayResY: %d\nScaledBorderAndShadow: yes\n\n", W, H))
            f:write("[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n")
            f:write("Style: Default," .. o.font .. ",20,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,0,0,0,1\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n")
            for _, ev in ipairs(a.ev) do f:write("Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,," .. ev .. "\n") end
            f:close()
        end
        local t = io.open(dump .. ".thumbs", "w")
        if t then
            for slot = 1, MAX_SLOTS do
                local w = thumbs.want[slot]
                if w then t:write(string.format("%s\t%d\t%d\t%d\t%d\n", w.file, w.x, w.y, w.w, w.h)) end
            end
            t:close()
        end
    end
end

-- Периодическое обновление: часы, OSD плеера, тосты, горячее подключение флешек
local last_vis, last_clock, last_toast = false, "", false
mp.add_periodic_timer(0.2, function()
    local toast_on = toast_msg ~= nil and now() < toast_until
    if mode == "player" then
        local vis = mp.get_property_bool("pause") or now() < osd_until or cur.kind == "audio" or cur.loading or info_open
            or now() < vol_until or now() - seek_fx.t < 1 or upnext_left() ~= nil
        if vis or vis ~= last_vis or toast_on ~= last_toast then request_render() end
        last_vis = vis
    elseif mode == "reader" then
        local clock = os.date("%H:%M")
        if Book.busy() or clock ~= last_clock or toast_on ~= last_toast then request_render() end
        last_clock = clock
    else
        local clock = os.date("%H:%M")
        if clock ~= last_clock or toast_on ~= last_toast then request_render() end
        last_clock = clock
    end
    last_toast = toast_on
end)

local drive_sig = nil
mp.add_periodic_timer(2, function()
    if mode ~= "browser" then return end
    if B.path == nil then
        local items = find_home_items()
        local sig = drives_signature(items)
        if sig ~= drive_sig then
            local was = drive_sig
            drive_sig = sig
            if was then
                local it = B.items[B.cursor]
                B.items = items
                B.cursor = clamp(B.cursor, 1, math.max(1, #items))
                if it then focus_path(it.path) end
                request_render()
            end
        end
    elseif not utils.file_info(B.path) then
        go_home("Накопитель отключён")
    end
end)

mp.register_event("shutdown", function() save_state() end)

-- Мост геймпада: deck-gamepad.py читает /dev/input и шлёт keydown/keyup в IPC
local function start_gamepad_bridge()
    if not o.gamepad_bridge then return end
    local script = mp.command_native({ "expand-path", "~~/bin/deck-gamepad.py" })
    if not script or not utils.file_info(script) then
        msg.warn("deck-gamepad.py не найден")
        return
    end
    local sock = ensure_ipc()
    mp.command_native_async({ name = "subprocess", args = { o.python, script, sock },
        playback_only = false, capture_stdout = true, capture_stderr = true }, function(_, res)
        if res and res.status ~= 0 and not res.killed_by_us then
            msg.warn("мост геймпада завершился: " .. tostring(res.status) .. " " .. tostring(res.stderr or res.error_string))
            toast("Геймпад недоступен — работает сенсорный экран", 4)
        end
    end)
end

mp.register_script_message("deck-gamepad", function(text)
    msg.info(text)
    if text:find("не ") or text:find("нет ") then toast(text, 4) end
end)

-- Старт
probe_thumbs()
start_gamepad_bridge()
set_bindings(browser_bindings())
load_items()
drive_sig = drives_signature(B.items)
restore_location(state.last_dir)
request_render()
msg.info("Deck Player запущен, данные: " .. DATA_DIR)
