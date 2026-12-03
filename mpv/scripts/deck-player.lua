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

local state = { progress = {}, watched = {}, last_dir = nil, sort = 1, show_all = false, volume = nil }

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

local function kind_of(path)
    local ext = path and path:match("%.([^%./]+)$")
    return ext and EXT[ext:lower()] or "video"
end

local C = {
    bg = "#0B0E13", row_sel = "#1A2431", text = "#F2F5FA", text2 = "#C3CCD8",
    muted = "#7D8797", faint = "#2A313C", dark = "#000000", white = "#FFFFFF",
    accent = o.accent, violet = "#7B5CFF",
    video = "#FF5C7A", audio = "#2FD39A", image = "#FFB547", dir = "#8C9BFF",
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
    elseif kind == "check" then
        a:shape(poly({ cx - s * 0.4, cy, cx - s * 0.26, cy - s * 0.14, cx - s * 0.1, cy + s * 0.04,
            cx + s * 0.3, cy - s * 0.36, cx + s * 0.44, cy - s * 0.22, cx - s * 0.1, cy + s * 0.32 }), color, alpha)
    elseif kind == "pause" then
        a:shape(rrect(cx - s * 0.32, cy - s * 0.4, s * 0.22, s * 0.8, s * 0.05), color, alpha)
        a:shape(rrect(cx + s * 0.1, cy - s * 0.4, s * 0.22, s * 0.8, s * 0.05), color, alpha)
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

local function draw_bg(a, glow)
    a:shape(rrect(0, 0, W, H, 0), C.bg, 0)
    if glow ~= false then
        a:shape(circle(W * 0.1, -60, 380), C.accent, 0xD8, "\\blur100")
        a:shape(circle(W * 0.98, H + 80, 340), C.violet, 0xDC, "\\blur100")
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
-- Миниатюры: отдельный процесс mpv рендерит кадр в raw BGRA,
-- который выводится через overlay-add.
---------------------------------------------------------------------------

local thumbs = { status = {}, queue = {}, running = 0, want = {}, shown = {} }
local MAX_SLOTS = 24
local mode = "browser"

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

local run_thumb_jobs
run_thumb_jobs = function()
    while thumbs.running < o.thumb_workers and #thumbs.queue > 0 do
        local job = table.remove(thumbs.queue, 1)
        if not thumbs.status[job.file] then
            thumbs.status[job.file] = "pending"
            thumbs.running = thumbs.running + 1
            local tmp = job.file .. ".tmp"
            local vf = string.format("lavfi=[scale=%d:%d:force_original_aspect_ratio=increase:flags=bicubic,crop=%d:%d,setsar=1,format=bgra]",
                job.w, job.h, job.w, job.h)
            local args = { o.mpv_bin, "--no-config", "--msg-level=all=no", "--no-audio", "--no-sub",
                "--hwdec=no", "--frames=1", "--vf=" .. vf, "--ovc=rawvideo", "--of=rawvideo", "--o=" .. tmp }
            if job.kind == "video" then args[#args + 1] = "--start=20%" end
            args[#args + 1] = "--"
            args[#args + 1] = job.path
            mp.command_native_async({ name = "subprocess", args = args, playback_only = false,
                capture_stdout = true, capture_stderr = true }, function()
                thumbs.running = thumbs.running - 1
                local sz = file_size(tmp)
                if sz and sz >= job.w * job.h * 4 then
                    os.rename(tmp, job.file)
                    thumbs.status[job.file] = "ready"
                else
                    os.remove(tmp)
                    local m = io.open(job.file .. ".fail", "w")
                    if m then m:close() end
                    thumbs.status[job.file] = "fail"
                end
                if mode == "browser" then request_render() end
                run_thumb_jobs()
            end)
        end
    end
end

local function thumb_request(slot, it, x, y, w, h)
    if not o.thumbnails or slot > MAX_SLOTS then return false end
    local pw, ph = round(w * SCALE), round(h * SCALE)
    local key = hash(it.path .. "|" .. tostring(it.size) .. "|" .. tostring(it.mtime))
    local file = string.format("%s/%s_%dx%d.bgra", THUMB_DIR, key, pw, ph)
    local st = thumb_status(file, pw * ph * 4)
    if st == "ready" then
        thumbs.want[slot] = { file = file, x = round(x * SCALE), y = round(y * SCALE), w = pw, h = ph }
        return true
    elseif st == nil then
        thumbs.queue[#thumbs.queue + 1] = { file = file, path = it.path, kind = it.kind, w = pw, h = ph }
    end
    return false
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
            local ext = n:match("%.([^%./]+)$")
            local lext = ext and ext:lower()
            local kind = lext and EXT[lext] or "other"
            if kind ~= "other" or state.show_all then
                local p = join(path, n)
                local fi = utils.file_info(p)
                items[#items + 1] = { name = n, title = ext and n:sub(1, #n - #ext - 1) or n, ext = lext,
                    path = p, kind = kind, size = fi and fi.size, mtime = fi and fi.mtime, key = sort_key(n) }
            end
        end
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
    { "Videos", "Видео" }, { "Music", "Музыка" }, { "Pictures", "Изображения" }, { "Downloads", "Загрузки" },
}

local function find_home_items()
    local items, seen = {}, {}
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
        if r ~= "" and utils.file_info(r) then add_drive(r, "drive", "Папка · " .. r) end
    end
    local rfi = utils.file_info(RECV_DIR)
    if rfi and rfi.is_dir then
        add_drive(RECV_DIR, "home", "Steam Deck · ~/Videos/Deck Player")
        items[#items].title = "Принятые по Wi-Fi"
        items[#items].kind = "wifi"
    end
    for _, hd in ipairs(HOME_DIRS) do
        local p = join(HOME, hd[1])
        local fi = utils.file_info(p)
        if fi and fi.is_dir and utils.readdir(p) then
            local n = #items
            add_drive(p, "home", "Steam Deck · ~/" .. hd[1])
            if #items > n then items[#items].title = hd[2] end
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

local function activate()
    local it = B.items[B.cursor]
    if not it then return end
    if it.wifi then open_wifi()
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
        state.progress[path] = { pos = math.floor(pos), dur = dur and math.floor(dur) }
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
end)

mp.register_event("start-file", function()
    pending_load = false
    cur.path = mp.get_property("path")
    cur.kind = kind_of(cur.path)
    cur.pos, cur.dur, cur.loading, cur.has_cover = nil, nil, true, false
    mp.set_property_number("video-zoom", 0)
    mp.set_property_number("video-pan-x", 0)
    mp.set_property_number("video-pan-y", 0)
    request_render()
end)

mp.register_event("file-loaded", function()
    cur.loading = false
    cur.has_cover = mp.get_property_native("current-tracks/video") ~= nil
    if cur.kind == "audio" then
        mp.set_property_number("file-local-options/video-margin-ratio-left", 0.06)
        mp.set_property_number("file-local-options/video-margin-ratio-right", 0.5)
        mp.set_property_number("file-local-options/video-margin-ratio-top", 0.12)
        mp.set_property_number("file-local-options/video-margin-ratio-bottom", 0.27)
    elseif cur.path and cur.path:lower():match("%.gif$") then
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
    toast("Громкость " .. round(mp.get_property_number("volume", 0)) .. "%", 1.2)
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

local function list_rows() return math.max(1, math.floor((H - 72 - 8 - 120) / 76)) end

local function move(d)
    if #B.items == 0 then return end
    B.cursor = clamp(B.cursor + d, 1, #B.items)
    request_render()
end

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
        { K.up, function() move(-1) end, true },
        { K.down, function() move(1) end, true },
        { K.lb, function() move(-list_rows()) end, true },
        { K.rb, function() move(list_rows()) end, true },
        { K.lt, function() move(-#B.items) end },
        { K.rt, function() move(#B.items) end },
        { K.ok, activate },
        { K.right, function() local it = B.items[B.cursor]; if it and it.is_dir then open_dir(it) end end },
        { K.back, browser_back },
        { K.left, function() go_back() end },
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
        { { "WHEEL_UP" }, function() move(-1) end },
        { { "WHEEL_DOWN" }, function() move(1) end },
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

local LIST_TOP, ROW_H, FOOT_H = 120, 76, 72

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

local function draw_header(a)
    a:shape(rrect(48, 30, 48, 48, 14), C.accent, 0, "\\blur0.6")
    icon(a, "play", 74, 54, 24, C.white, 0)
    local tx = 116
    local maxw = W - tx - 220
    local crumb = crumb_text()
    if text_width(crumb, 15) > maxw then
        -- обрезаем слева, чтобы было видно текущий уровень
        local chars = {}
        for c in utf8_iter(crumb) do chars[#chars + 1] = c end
        local s, w = "", text_width("… ", 15)
        for i = #chars, 1, -1 do
            local cw = char_w(chars[i]) * 15
            if w + cw > maxw then break end
            s = chars[i] .. s; w = w + cw
        end
        crumb = "… " .. s
    end
    a:text(tx, 40, crumb, 15, C.muted, { bold = true })
    a:text(tx, 68, fit(title_text(), 30, maxw), 30, C.text, { bold = true })
    if B.path or B.screen then
        add_hit(40, 20, tx + 260, 90, function() if B.screen then B.close_screen() else go_back() end end)
    end
    draw_status(a, 46)
end

local function draw_footer(a, it)
    local y = H - FOOT_H / 2
    a:shape(rrect(48, H - FOOT_H, W - 96, 1, 0), C.faint, 0x20)
    local open_label = "Открыть"
    if it and not it.is_dir and not it.wifi then open_label = (it.kind == "image") and "Смотреть" or "Играть" end
    local list = {}
    if it then list[#list + 1] = { "A", open_label, activate } end
    list[#list + 1] = { "B", B.path and "Назад" or "Выход", browser_back }
    if B.path then
        list[#list + 1] = { "X", "Играть всё", function() play_folder(false) end }
        list[#list + 1] = { "Y", "Сорт.: " .. SORTS[state.sort], function()
            state.sort = state.sort % #SORTS + 1; reload_keep_focus()
        end }
        list[#list + 1] = { "VIEW", "Все файлы: " .. (state.show_all and "вкл" or "выкл"), function()
            state.show_all = not state.show_all; reload_keep_focus()
        end }
    end
    draw_hints(a, 48, y, list)
    if #B.items > 0 then
        a:text(W - 48, y, B.cursor .. " / " .. #B.items, 18, C.muted, { an = 6, bold = true })
    end
end

local function item_sub(it)
    if it.wifi then
        if R.url then return "Включён · " .. R.url, C.wifi end
        return "Передать файлы с компьютера по сети", C.muted
    end
    if it.sub then return it.sub, C.muted end
    local date = it.mtime and os.date("%d.%m.%Y", it.mtime) or ""
    if it.is_dir then return "Папка" .. (date ~= "" and (" · " .. date) or ""), C.muted end
    local size = fmt_size(it.size)
    local pr = state.progress[it.path]
    if pr and pr.pos then
        local s = "Продолжить с " .. fmt_time(pr.pos)
        if pr.dur then s = s .. " из " .. fmt_time(pr.dur) end
        return s .. " · " .. size, C.accent
    end
    if state.watched[it.path] then return "Просмотрено · " .. size, C.ok end
    return size .. (date ~= "" and (" · " .. date) or ""), C.muted
end

local function draw_empty(a, kind, title, sub)
    local cy = H / 2 - 20
    a:shape(circle(W / 2, cy - 40, 64), kind_color(kind), 0xD0)
    icon(a, kind, W / 2, cy - 40, 60, kind_color(kind), 0)
    a:text(W / 2, cy + 64, title, 30, C.text, { an = 5, bold = true })
    a:text(W / 2, cy + 104, sub, 19, C.muted, { an = 5 })
end

local function draw_spinner(a, cx, cy)
    local t = now()
    for i = 0, 7 do
        local ang = i / 8 * math.pi * 2
        local phase = ((t * 8) - i) % 8
        local alpha = clamp(math.floor(phase * 28), 0, 0xE0)
        a:shape(circle(cx + math.cos(ang) * 22, cy + math.sin(ang) * 22, 5), C.white, alpha)
    end
end

local function render_wifi(a)
    draw_bg(a)
    draw_header(a)
    local x0, y0, cw, ch = 40, 116, W - 80, 268
    a:shape(rrect(x0, y0, cw, ch, 24), C.wifi, 0xA0, "\\blur18")
    a:shape(rrect(x0, y0, cw, ch, 24), "#0F1820", 0)
    a:shape(rrect(x0 + 1, y0 + 1, cw - 2, ch - 2, 23), C.wifi, 0xEC)
    local icx, icy = x0 + 120, y0 + ch / 2
    a:shape(circle(icx, icy, 70), C.wifi, 0xD4)
    icon(a, "wifi", icx, icy, 78, C.wifi, 0)
    local tx = x0 + 230
    local maxw = x0 + cw - tx - 32
    if R.url then
        a:text(tx, y0 + 52, "Откройте в браузере на Mac или ПК:", 20, C.text2)
        a:text(tx, y0 + 104, fit(R.url, 48, maxw), 48, C.text, { bold = true })
        if R.host then a:text(tx, y0 + 152, fit("или  " .. R.host, 20, maxw), 20, C.wifi, { bold = true }) end
        a:text(tx, y0 + 198, "Компьютер и Steam Deck должны быть в одной Wi-Fi сети", 17, C.muted)
        a:text(tx, y0 + 226, fit("Файлы сохраняются в ~/Videos/Deck Player"
            .. (R.free and ("  ·  свободно " .. fmt_size(R.free)) or ""), 17, maxw), 17, C.muted)
    elseif R.running then
        draw_spinner(a, tx + 24, y0 + ch / 2)
        a:text(tx + 64, y0 + ch / 2, "Включаю приём…", 26, C.text, { bold = true })
    else
        a:text(tx, y0 + ch / 2 - 22, R.error and "Не удалось включить приём" or "Приём выключен", 32, C.text, { bold = true })
        a:text(tx, y0 + ch / 2 + 22, fit(R.error or "Нажмите Y, чтобы включить", 19, maxw), 19, C.muted)
    end

    local y = y0 + ch + 44
    if R.current then
        local c = R.current
        local frac = c.total > 0 and clamp(c.done / c.total, 0, 1) or 0
        a:text(48, y, "ПРИНИМАЮ", 15, C.muted, { bold = true })
        a:text(48, y + 34, fit(c.name, 24, W - 96 - 260), 24, C.text, { bold = true })
        a:text(W - 48, y + 34, string.format("%d%%  ·  %s/с", math.floor(frac * 100), fmt_size(c.speed)), 19, C.text2,
            { an = 6, bold = true })
        a:shape(rrect(48, y + 60, W - 96, 8, 4), C.white, 0xD8)
        a:shape(rrect(48, y + 60, math.max(8, (W - 96) * frac), 8, 4), C.wifi, 0)
        a:text(48, y + 88, fmt_size(c.done) .. " из " .. fmt_size(c.total), 16, C.muted)
        y = y + 128
    elseif R.url then
        a:text(48, y + 4, "Ожидание файлов…", 20, C.muted, { bold = true })
        y = y + 52
    end
    if #R.recent > 0 then
        a:text(48, y, "ПОЛУЧЕНО", 15, C.muted, { bold = true })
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

    a:shape(rrect(48, H - FOOT_H, W - 96, 1, 0), C.faint, 0x20)
    draw_hints(a, 48, H - FOOT_H / 2, {
        { "A", "Открыть принятые", function() B.open_received() end },
        { "Y", R.running and "Выключить приём" or "Включить приём", toggle_receiver },
        { "B", "Назад", close_wifi },
    })
end

local function render_browser(a)
    if B.screen == "wifi" then render_wifi(a); return end
    draw_bg(a)
    draw_header(a)

    local items = B.items
    local list_top = LIST_TOP
    local has_drive = false
    for _, it in ipairs(items) do if it.drive then has_drive = true; break end end

    if not B.path and not has_drive then
        if #items == 0 then
            draw_empty(a, "drive", "Вставьте флешку или карту microSD",
                "Накопитель появится здесь автоматически")
            draw_footer(a, nil)
            return
        end
        -- баннер «нет флешки» над внутренними папками
        a:shape(rrect(40, list_top, W - 80, 92, 18), C.accent, 0xE4)
        a:shape(circle(96, list_top + 46, 28), C.accent, 0xB0)
        icon(a, "drive", 96, list_top + 46, 34, C.accent, 0)
        a:text(144, list_top + 34, "Флешка не найдена", 24, C.text, { bold = true })
        a:text(144, list_top + 62, "Вставьте USB-накопитель или microSD — список обновится сам", 17, C.text2)
        list_top = list_top + 110
    elseif B.error then
        draw_empty(a, "other", "Не удалось открыть папку", tostring(B.error))
        draw_footer(a, nil)
        return
    elseif #items == 0 then
        draw_empty(a, "dir", "Здесь нет медиафайлов",
            state.show_all and "Папка пуста" or "Нажмите View, чтобы показать все файлы")
        draw_footer(a, nil)
        return
    end

    local bottom = H - FOOT_H - 8
    local rows = math.max(1, math.floor((bottom - list_top) / ROW_H))
    if B.center then
        B.top = B.cursor - math.floor(rows / 2)
        B.center = false
    end
    if B.cursor < B.top then B.top = B.cursor end
    if B.cursor >= B.top + rows then B.top = B.cursor - rows + 1 end
    B.top = clamp(B.top, 1, math.max(1, #items - rows + 1))

    local rx, rw, rh = 40, W - 80 - 16, ROW_H - 8
    local slot = 0
    for i = B.top, math.min(#items, B.top + rows - 1) do
        local it = items[i]
        local y = list_top + (i - B.top) * ROW_H
        local sel = i == B.cursor
        local kc = kind_color(it.kind)
        if sel then
            a:shape(rrect(rx, y, rw, rh, 16), C.accent, 0xA8, "\\blur14")
            a:shape(rrect(rx, y, rw, rh, 16), C.row_sel, 0)
            a:shape(rrect(rx + 1, y + 1, rw - 2, rh - 2, 15), C.accent, 0xD0)
        end
        -- плитка/миниатюра
        local tw, th = 96, 54
        local tx, ty = rx + 14, y + (rh - th) / 2 - 1
        a:shape(rrect(tx, ty, tw, th, 10), kc, sel and 0xB4 or 0xD0)
        slot = slot + 1
        local has_thumb = false
        if it.kind == "video" or it.kind == "image" or it.kind == "audio" then
            has_thumb = thumb_request(slot, it, tx, ty, tw, th)
        end
        if not has_thumb then icon(a, it.kind, tx + tw / 2, ty + th / 2, 28, kc, 0) end
        local pr = state.progress[it.path]
        if pr and pr.pos and pr.dur and pr.dur > 0 then
            a:shape(rrect(tx, ty + th + 3, tw, 4, 2), C.white, 0xC0)
            a:shape(rrect(tx, ty + th + 3, math.max(4, tw * clamp(pr.pos / pr.dur, 0, 1)), 4, 2), C.accent, 0)
        end
        -- текст
        local nx = tx + tw + 20
        local right_w = it.ext and (text_width(it.ext:upper(), 14) + 40) or 40
        local maxw = rx + rw - nx - right_w - 20
        a:text(nx, y + rh / 2 - 12, fit(it.title, 24, maxw), 24, sel and C.text or C.text2, { bold = sel })
        local sub, sub_col = item_sub(it)
        a:text(nx, y + rh / 2 + 15, fit(sub, 16, maxw), 16, sub_col, { bold = sub_col ~= C.muted })
        -- правая часть
        local ex = rx + rw - 20
        if it.wifi then
            if R.running then
                a:shape(rrect(ex - 52, y + rh / 2 - 13, 52, 26, 8), C.wifi, 0xC0)
                a:text(ex - 26, y + rh / 2 + 1, "ВКЛ", 14, C.wifi, { an = 5, bold = true })
            end
        elseif it.is_dir then
            icon(a, "chevron", ex - 8, y + rh / 2, 22, sel and C.text or C.muted, 0)
        elseif it.ext then
            local bt = it.ext:upper()
            local bw = text_width(bt, 14) + 20
            local bx = ex - bw
            a:shape(rrect(bx, y + rh / 2 - 13, bw, 26, 8), kc, 0xC8)
            a:text(bx + bw / 2, y + rh / 2 + 1, bt, 14, kc, { an = 5, bold = true })
            if state.watched[it.path] and not pr then
                a:shape(circle(bx - 22, y + rh / 2, 12), C.ok, 0xB0)
                icon(a, "check", bx - 22, y + rh / 2, 14, C.ok, 0)
            end
        end
        local idx = i
        add_hit(rx, y, rx + rw, y + rh, function()
            if B.cursor == idx then activate() else B.cursor = idx; request_render() end
        end)
    end

    -- полоса прокрутки
    if #items > rows then
        local track_h = rows * ROW_H - 8
        local sx = W - 46
        a:shape(rrect(sx, list_top, 4, track_h, 2), C.white, 0xE8)
        local th = math.max(28, track_h * rows / #items)
        local ty = list_top + (track_h - th) * (B.top - 1) / math.max(1, #items - rows)
        a:shape(rrect(sx, ty, 4, th, 2), C.text, 0x60)
    end

    draw_footer(a, items[B.cursor])
end

---------------------------------------------------------------------------
-- Рендер: плеер
---------------------------------------------------------------------------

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

local function draw_progress(a, y, pos, dur)
    local x1, x2 = 48, W - 48
    local w = x2 - x1
    a:shape(rrect(x1, y - 3, w, 6, 3), C.white, 0xB8)
    local frac = (dur and dur > 0 and pos) and clamp(pos / dur, 0, 1) or 0
    local cache = mp.get_property_number("demuxer-cache-time")
    if cache and dur and dur > 0 and pos then
        local cf = clamp(cache / dur, frac, 1)
        a:shape(rrect(x1, y - 3, w * cf, 6, 3), C.white, 0x90)
    end
    -- главы
    for _, ch in ipairs(mp.get_property_native("chapter-list") or {}) do
        if dur and dur > 0 and ch.time and ch.time > 0 then
            a:shape(rrect(x1 + w * ch.time / dur - 1, y - 3, 2, 6, 0), C.bg, 0x40)
        end
    end
    if frac > 0 then a:shape(rrect(x1, y - 3, math.max(6, w * frac), 6, 3), C.accent, 0) end
    a:shape(circle(x1 + w * frac, y, 12), C.accent, 0x90, "\\blur4")
    a:shape(circle(x1 + w * frac, y, 8), C.white, 0)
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

local function draw_info(a)
    local lines = {}
    local function add(k, v) if v and v ~= "" then lines[#lines + 1] = { k, tostring(v) } end end
    add("Файл", cur.path and basename(cur.path))
    local vw, vh = mp.get_property_number("video-params/w"), mp.get_property_number("video-params/h")
    local vcodec = mp.get_property("video-codec")
    if vw and vh then
        local fps = mp.get_property_number("container-fps")
        add("Видео", string.format("%s · %d×%d%s", (vcodec or ""):match("^[^%s]+") or "", vw, vh,
            fps and string.format(" · %.3g fps", fps) or ""))
        local hw = mp.get_property("hwdec-current")
        add("Декодер", (hw and hw ~= "no" and hw ~= "") and ("аппаратный (" .. hw .. ")") or "программный")
    end
    local at = mp.get_property_native("current-tracks/audio")
    if at then add("Аудио", track_desc(at)) end
    local st = mp.get_property_native("current-tracks/sub")
    add("Субтитры", st and track_desc(st) or "выкл")
    local vb, ab = mp.get_property_number("video-bitrate"), mp.get_property_number("audio-bitrate")
    if vb or ab then
        add("Битрейт", string.format("%s%s", vb and (round(vb / 1000) .. " кбит/с видео") or "",
            ab and ((vb and " · " or "") .. round(ab / 1000) .. " кбит/с аудио") or ""))
    end
    add("Размер", fmt_size(mp.get_property_number("file-size")))
    add("Скорость", string.format("%.2g×", mp.get_property_number("speed", 1)))

    local pw = 520
    local px, py = W - 48 - pw, 104
    local ph = 64 + #lines * 34
    a:shape(rrect(px, py, pw, ph, 20), C.dark, 0x40, "\\blur8")
    a:shape(rrect(px, py, pw, ph, 20), "#121821", 0x10)
    a:text(px + 24, py + 32, "Информация", 22, C.text, { bold = true })
    for i, l in ipairs(lines) do
        local ly = py + 40 + i * 34
        a:text(px + 24, ly, l[1], 17, C.muted)
        a:text(px + 140, ly, fit(l[2], 17, pw - 164), 17, C.text2, { bold = true })
    end
end

local function render_player(a)
    local paused = mp.get_property_bool("pause")
    local pos = cur.pos
    local dur = mp.get_property_number("duration") or cur.dur
    local t = now()
    local is_audio = cur.kind == "audio"
    local is_image = cur.kind == "image"
    local visible = paused or t < osd_until or is_audio or cur.loading or info_open

    if cur.loading and not is_audio then
        a:shape(rrect(0, 0, W, H, 0), C.bg, 0)
        draw_spinner(a, W / 2, H / 2 - 20)
        a:text(W / 2, H / 2 + 40, "Загрузка…", 20, C.muted, { an = 5, bold = true })
        draw_toast(a, 120)
        return
    end

    if is_audio then
        -- экран музыки: обложка слева (через video-margin-ratio), информация справа
        local art_x1, art_x2, art_y1, art_y2 = W * 0.06, W * 0.5, H * 0.12, H * 0.73
        local side = math.min(art_x2 - art_x1, art_y2 - art_y1)
        local ax, ay = (art_x1 + art_x2 - side) / 2, (art_y1 + art_y2 - side) / 2
        if not cur.has_cover then
            draw_bg(a)
            a:shape(rrect(ax, ay, side, side, 28), C.audio, 0xC8, "\\blur20")
            a:shape(rrect(ax, ay, side, side, 28), "#16231F", 0)
            icon(a, "audio", ax + side / 2, ay + side / 2, side * 0.42, C.audio, 0)
        else
            a:shape(circle(W * 0.98, H + 80, 340), C.violet, 0xDC, "\\blur100")
        end
        local tx = W * 0.54
        local maxw = W - 48 - tx
        local y = H * 0.24
        local pl = playlist_label()
        a:text(tx, y, pl and ("ТРЕК " .. pl:gsub("из", "ИЗ")) or "СЕЙЧАС ИГРАЕТ", 16, C.muted, { bold = true })
        y = y + 48
        for _, line in ipairs(wrap2(player_title(), 40, maxw)) do
            a:text(tx, y, line, 40, C.text, { bold = true })
            y = y + 50
        end
        local artist = meta("artist") or meta("album_artist")
        if artist then a:text(tx, y + 4, fit(artist, 26, maxw), 26, C.audio, { bold = true }); y = y + 40 end
        local album = meta("album")
        if album then
            local date = meta("date")
            a:text(tx, y + 4, fit(album .. (date and (" · " .. date:sub(1, 4)) or ""), 21, maxw), 21, C.muted)
            y = y + 34
        end
        local at = mp.get_property_native("current-tracks/audio")
        if at then
            local sr = mp.get_property_number("audio-params/samplerate")
            a:text(tx, y + 14, fit(track_desc(at) .. (sr and (" · " .. string.format("%.1f", sr / 1000):gsub("%.0$", ""):gsub("%.", ",") .. " кГц") or ""), 16, maxw),
                16, C.muted)
        end
        if paused then
            a:shape(rrect(tx, H * 0.24 - 72, 120, 34, 17), C.white, 0xD0)
            a:text(tx + 60, H * 0.24 - 55, "ПАУЗА", 15, C.text, { an = 5, bold = true })
        end
    end

    if not visible then draw_toast(a, 64); return end

    -- верхняя и нижняя «шторки»-градиенты
    if not is_audio then
        a:shape(rrect(-200, -260, W + 400, 380, 0), C.dark, 0x48, "\\blur60")
        a:shape(rrect(-200, H - 150, W + 400, 400, 0), C.dark, 0x30, "\\blur60")
    end

    if not is_audio then
        local pl = playlist_label()
        local sub = {}
        if pl then sub[#sub + 1] = pl end
        if cur.path then
            local parent = cur.path:match("([^/]+)/[^/]+$")
            if parent then sub[#sub + 1] = parent end
        end
        if is_image and slideshow_timer then sub[#sub + 1] = "слайд-шоу" end
        a:text(48, 46, fit(player_title(), 28, W - 300), 28, C.text, { bold = true, bord = 1.2, bord_alpha = 0xA0 })
        a:text(48, 80, table.concat(sub, "  ·  "), 17, C.text2, { bord = 1, bord_alpha = 0xA0 })
        draw_status(a, 46)
    else
        draw_status(a, 46)
    end

    if paused and not is_audio and not is_image then
        a:shape(circle(W / 2, H / 2, 58), C.dark, 0x60, "\\blur2")
        icon(a, "pause", W / 2, H / 2, 52, C.white, 0)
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
        draw_progress(a, H - 104, pos, dur)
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

    if info_open then draw_info(a) end
    draw_toast(a, 132)
end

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
        if vis or vis ~= last_vis or toast_on ~= last_toast then request_render() end
        last_vis = vis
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
start_gamepad_bridge()
set_bindings(browser_bindings())
load_items()
drive_sig = drives_signature(B.items)
restore_location(state.last_dir)
request_render()
msg.info("Deck Player запущен, данные: " .. DATA_DIR)
