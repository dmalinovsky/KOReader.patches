-- Fast, LuaJIT-friendly top status bar for KOReader (Kaleido 3 tuned)
-- Based on patches by @oh1apps, @sebdelsol, and @mysiak

local Blitbuffer = require("ffi/blitbuffer")
local TextWidget = require("ui/widget/textwidget")
local ProgressWidget = require("ui/widget/progresswidget")
local NetworkMgr = require("ui/network/manager")
local BD = require("ui/bidi")
local Geom = require("ui/geometry")
local Device = require("device")
local Font = require("ui/font")
local UIManager = require("ui/uimanager")
local util = require("util")
local datetime = require("datetime")
local time = require("ui/time")
local Screen = Device.screen
local _ = require("gettext")
local T = require("ffi/util").template
local ReaderView = require("apps/reader/modules/readerview")
local ReaderMenu = require("apps/reader/modules/readermenu")
local Event = require("ui/event")
local CreDocument = require("document/credocument")
local ReaderDogear = require("apps/reader/modules/readerdogear")

local floor = math.floor
local ceil = math.ceil
local max = math.max
local min = math.min
local concat = table.concat

-- Available header items
local HEADER_ITEMS = {
    time = { name = T(_("Current time (%1)"), "⌚"), has_icon = true },
    battery = { name = T(_("Battery percentage (%1)"), ""), has_icon = true },
    wifi = { name = T(_("Wi-Fi status (%1)"), "") },
    percentage = { name = T(_("Progress percentage (%1)"), "%"), has_icon = true },
    page_progress = { name = T(_("Current page (%1)"), "/") },
    pages_left_book = { name = T(_("Pages left in book (%1)"), "→"), has_icon = true },
    pages_left = { name = T(_("Pages left in chapter (%1)"), "⇒"), has_icon = true },
    chapter_progress = { name = T(_("Current page in chapter (%1)"), "//"), has_icon = true },
    book_time_to_read = { name = T(_("Time left to finish book (%1)"), "⏳"), has_icon = true },
    chapter_time_to_read = { name = T(_("Time left to finish chapter (%1)"), "⤻"), has_icon = true },
    title = { name = _("Book title") },
    author = { name = _("Book author") },
    chapter = { name = _("Chapter title") },
    frontlight = { name = T(_("Brightness level (%1)"), "☼"), has_icon = true },
    frontlight_warmth = { name = T(_("Warmth level (%1)"), "⊛"), has_icon = true },
    mem_usage = { name = T(_("KOReader memory usage (%1)"), ""), has_icon = true },
    bookmark_count = { name = T(_("Bookmark count (%1)"), "\u{F097}"), has_icon = true },
    spacer = { name = _("Dynamic filler") },
}

local ITEMS_ORDER = {
    "time", "battery", "wifi", "percentage", "page_progress", "chapter_progress",
    "pages_left_book", "pages_left",
    "book_time_to_read", "chapter_time_to_read",
    "title", "author", "chapter",
    "frontlight", "frontlight_warmth", "mem_usage", "bookmark_count",
    "spacer",
}

local SEPARATOR_STYLES = {
    "  ",
    " • ",
    " - ",
    " ○ ",
    " : ",
    "custom",
}

-- Neutral high-contrast grayscale colors tuned for Kaleido 3
local DEFAULT_PB_COLORS = {
    read = "#333333",
    unread = "#BDBDBD",
    marker = "#111111",
}

local HEADER_FONT_FACE = "ffont"
local HEADER_FONT_COLOR = Blitbuffer.COLOR_BLACK

local _cached_settings = nil

local function newDefaultSettings()
    return {
        enabled = true,
        items = { "time", "battery", "spacer", "percentage" },
        separator_style = 1,
        item_separator = "  ",
        show_progress_bar = true,
        progress_bar_height = 4,
        progress_bar_mode = "book", -- "book" or "chapter"
        chapter_markers = "none", -- "none", "main", or "all"
        font_size = 14,
        font_bold = false,
        custom_separator = " - ",
        header_top_margin = 2,
        header_side_margin = 10,
        header_bottom_margin = 2,
        follow_book_margins = false,
        hide_icons = {},
        wifi_on_only = false,
        title_max_width = 100,
        author_max_count = 2,
        progress_bar_read_color = DEFAULT_PB_COLORS.read,
        progress_bar_unread_color = DEFAULT_PB_COLORS.unread,
        progress_bar_marker_color = DEFAULT_PB_COLORS.marker,
    }
end

local function normalizeHexColor(hex)
    if type(hex) ~= "string" then
        return nil
    end
    hex = hex:match("^%s*(.-)%s*$")
    local r, g, b = hex:match("^#(%x)(%x)(%x)$")
    if r then
        return "#" .. r .. r .. g .. g .. b .. b
    end
    if hex:match("^#%x%x%x%x%x%x$") then
        return hex
    end
    return nil
end

local function parseColorOrDefault(hex, default_hex)
    local norm = normalizeHexColor(hex) or default_hex
    return Blitbuffer.colorFromString(norm) or Blitbuffer.colorFromString(default_hex)
end

local function normalizeSettings(s)
    for k, v in pairs(newDefaultSettings()) do
        if s[k] == nil then
            s[k] = v
        end
    end
    if SEPARATOR_STYLES[s.separator_style] == "custom" then
        s.item_separator = s.custom_separator
    else
        s.item_separator = SEPARATOR_STYLES[s.separator_style] or "  "
    end
    s.progress_bar_read_color = normalizeHexColor(s.progress_bar_read_color) or DEFAULT_PB_COLORS.read
    s.progress_bar_unread_color = normalizeHexColor(s.progress_bar_unread_color) or DEFAULT_PB_COLORS.unread
    s.progress_bar_marker_color = normalizeHexColor(s.progress_bar_marker_color) or DEFAULT_PB_COLORS.marker
    return s
end

local function getHeaderSettings()
    if _cached_settings then
        return _cached_settings
    end
    local settings = G_reader_settings:readSetting("custom_header")
    if not settings then
        settings = newDefaultSettings()
        G_reader_settings:saveSetting("custom_header", settings)
    else
        normalizeSettings(settings)
    end
    _cached_settings = settings
    return settings
end

local function hasItem(items_list, item_key)
    for i = 1, #items_list do
        if items_list[i] == item_key then
            return true
        end
    end
    return false
end

local function toggleItem(items_list, item_key)
    for i = 1, #items_list do
        if items_list[i] == item_key then
            table.remove(items_list, i)
            return
        end
    end
    table.insert(items_list, item_key)
end

local function getFooter(view)
    return view.footer or (view.ui and view.ui.view and view.ui.view.footer)
end

local function getCurrentPage(view)
    local footer = getFooter(view)
    return (footer and footer.pageno) or (view.state and view.state.page) or 1
end

local function getPageCount(view)
    local footer = getFooter(view)
    if footer and type(footer.pages) == "number" and footer.pages > 0 then
        return footer.pages
    end
    local doc = view.ui and view.ui.document
    if doc and doc.getPageCount then
        local n = doc:getPageCount()
        if type(n) == "number" and n > 0 then
            return n
        end
    end
    local doc_data = view.ui and view.ui.doc_settings and view.ui.doc_settings.data
    if doc_data and type(doc_data.doc_pages) == "number" and doc_data.doc_pages > 0 then
        return doc_data.doc_pages
    end
    return 1
end

local function ensureHeaderCache(view)
    local cache = view._header_cache
    if not cache then
        cache = {
            text_slots = {},
            gen_cache = {},
            group_texts = {},
            group_has_title = {},
            cur_items = {},
            layout_tokens = {},
        }
        view._header_cache = cache
    end
    return cache
end

local MEM_CACHE_TTL = time.s(15)

-- Generators
local GENERATORS = {}

function GENERATORS.time(self, h_settings)
    local time_string = datetime.secondsToHour(os.time(), G_reader_settings:isTrue("twelve_hour_clock")) or ""
    if time_string:match("^%d:") then
        time_string = "0" .. time_string
    end
    if h_settings.hide_icons["time"] then
        return time_string
    end
    return "⌚ " .. time_string
end

function GENERATORS.battery(self, h_settings)
    if not Device:hasBattery() then
        return ""
    end
    local power_dev = Device:getPowerDevice()
    local batt_lvl = power_dev:getCapacity() or 0
    if h_settings.hide_icons["battery"] then
        return batt_lvl .. "%"
    end
    local is_charging = power_dev:isCharging() or false
    local batt_prefix = power_dev:getBatterySymbol(power_dev:isCharged(), is_charging, batt_lvl) or ""
    return batt_prefix .. batt_lvl .. "%"
end

function GENERATORS.wifi(self, h_settings)
    if NetworkMgr:isWifiOn() then
        return ""
    elseif h_settings.wifi_on_only then
        return ""
    end
    return ""
end

function GENERATORS.percentage(self, h_settings)
    local pageno = getCurrentPage(self)
    local pages = getPageCount(self)
    local pct = min(100, max(0, floor((pageno / pages) * 100 + 0.5)))
    if h_settings.hide_icons["percentage"] then
        return pct .. "%"
    end
    return "(" .. pct .. "%)"
end

function GENERATORS.page_progress(self)
    return ("%d / %d"):format(getCurrentPage(self), getPageCount(self))
end

function GENERATORS.pages_left_book(self, h_settings)
    local pages = getPageCount(self)
    local remaining = max(0, pages - getCurrentPage(self))
    if h_settings.hide_icons["pages_left_book"] then
        return ("%d / %d"):format(remaining, pages)
    end
    return ("→ %d / %d"):format(remaining, pages)
end

function GENERATORS.pages_left(self, h_settings)
    if self.ui and self.ui.toc then
        local pageno = getCurrentPage(self)
        local left = self.ui.toc:getChapterPagesLeft(pageno)
        if left == nil then
            local doc = self.ui.document
            left = doc and doc.getTotalPagesLeft and doc:getTotalPagesLeft(pageno) or 0
        end
        if h_settings.hide_icons["pages_left"] then
            return ("%d"):format(left)
        end
        return ("⇒ %d"):format(left)
    end
    return ""
end

function GENERATORS.chapter_progress(self, h_settings)
    if self.ui and self.ui.toc then
        local pageno = getCurrentPage(self)
        local pages_chapter = self.ui.toc:getChapterPageCount(pageno) or 0
        if pages_chapter > 0 then
            local done = self.ui.toc:getChapterPagesDone(pageno)
            local pages_done = done and (done + 1) or pageno
            if h_settings.hide_icons["chapter_progress"] then
                return ("%d / %d"):format(pages_done, pages_chapter)
            end
            return ("%d // %d"):format(pages_done, pages_chapter)
        end
    end
    return ""
end

function GENERATORS.book_time_to_read(self, h_settings)
    local doc = self.ui and self.ui.document
    local stats = self.ui and self.ui.statistics
    if doc and stats and doc.getTotalPagesLeft and stats.getTimeForPages then
        local left = doc:getTotalPagesLeft(getCurrentPage(self))
        if type(left) == "number" then
            local time_str = stats:getTimeForPages(left)
            if time_str then
                if h_settings.hide_icons["book_time_to_read"] then
                    return time_str
                end
                return "⏳ " .. time_str
            end
        end
    end
    return ""
end

function GENERATORS.chapter_time_to_read(self, h_settings)
    local stats = self.ui and self.ui.statistics
    if stats and stats.getTimeForPages then
        local pageno = getCurrentPage(self)
        local toc = self.ui.toc
        local left = toc and toc.getChapterPagesLeft and toc:getChapterPagesLeft(pageno, true)
        local doc = self.ui.document
        if left == nil and doc and doc.getTotalPagesLeft then
            left = doc:getTotalPagesLeft(pageno)
        end
        if type(left) == "number" then
            local time_str = stats:getTimeForPages(left)
            if time_str then
                if h_settings.hide_icons["chapter_time_to_read"] then
                    return time_str
                end
                return "⤻ " .. time_str
            end
        end
    end
    return ""
end

function GENERATORS.title(self)
    return self.ui and self.ui.doc_props and self.ui.doc_props.display_title or ""
end

function GENERATORS.author(self, h_settings)
    if not self.ui or not self.ui.doc_props then
        return ""
    end
    local author = self.ui.doc_props.authors or ""
    if author:find("\n", 1, true) then
        local authors_list = util.splitToArray(author, "\n")
        local max_count = h_settings.author_max_count
        if #authors_list <= max_count then
            author = concat(authors_list, ", ")
        else
            author = concat(authors_list, ", ", 1, max_count) .. " et al."
        end
    end
    return author
end

function GENERATORS.chapter(self)
    if self.ui and self.ui.toc then
        return self.ui.toc:getTocTitleByPage(getCurrentPage(self)) or ""
    end
    return ""
end

function GENERATORS.frontlight(self, h_settings)
    if not Device:hasFrontlight() then
        return ""
    end
    local powerd = Device:getPowerDevice()
    local prefix = h_settings.hide_icons["frontlight"] and "" or "☼"
    if powerd:isFrontlightOn() then
        local level = powerd:frontlightIntensity() or 0
        local suffix = (Device:isCervantes() or Device:isKobo()) and "%" or ""
        return prefix .. level .. suffix
    end
    return prefix .. _("Off")
end

function GENERATORS.frontlight_warmth(self, h_settings)
    if not Device:hasNaturalLight() then
        return ""
    end
    local powerd = Device:getPowerDevice()
    local prefix = h_settings.hide_icons["frontlight_warmth"] and "" or "⊛"
    if powerd:isFrontlightOn() then
        local warmth = powerd:frontlightWarmth()
        if warmth then
            return prefix .. warmth .. "%"
        end
    end
    return prefix .. _("Off")
end

function GENERATORS.mem_usage(self, h_settings)
    local now = time.now()
    local cache = ensureHeaderCache(self)
    if not cache.mem_time or (now - cache.mem_time >= MEM_CACHE_TTL) then
        local statm = io.open("/proc/self/statm", "r")
        if statm then
            local _, rss = statm:read("*number", "*number")
            statm:close()
            cache.mem_mib = rss and floor(rss * (4096 / 1048576)) or nil
        else
            cache.mem_mib = nil
        end
        cache.mem_time = now
    end
    if not cache.mem_mib then
        return ""
    end
    local val = cache.mem_mib .. " MiB"
    if h_settings.hide_icons["mem_usage"] then
        return val
    end
    return " " .. val
end

function GENERATORS.bookmark_count(self, h_settings)
    if not self.ui or not self.ui.annotation then
        return ""
    end
    local count = self.ui.annotation:getNumberOfAnnotations() or 0
    if h_settings.hide_icons["bookmark_count"] then
        return tostring(count)
    end
    return "\u{F097}" .. count
end

local function trimTrailingSpaces(s)
    local i = #s
    while i > 0 do
        local b = s:byte(i)
        if b == 0x20 then
            i = i - 1
        elseif b == 0xA0 and i >= 2 and s:byte(i - 1) == 0xC2 then
            i = i - 2
        else
            break
        end
    end
    if i == #s then
        return s
    end
    return s:sub(1, i)
end

local function getOrCreateTextSlot(cache, slot_idx, raw_text, max_w, face, bold)
    if not raw_text or raw_text == "" or max_w <= 0 then
        return nil
    end
    local slots = cache.text_slots
    local slot = slots[slot_idx]
    if slot
        and slot.raw_text == raw_text
        and slot.max_w == max_w
        and slot.font_size == face.size
        and slot.bold == bold
    then
        return slot
    end

    local nbsp_text = raw_text:gsub(" ", "\u{00A0}")
    local w = TextWidget:new{
        text = BD.auto(nbsp_text),
        max_width = max_w,
        face = face,
        bold = bold,
        fgcolor = HEADER_FONT_COLOR,
        padding = 0,
    }
    local fitted, ellipsis = w:getFittedText()
    if ellipsis then
        local clean = BD.auto(trimTrailingSpaces(fitted) .. "…")
        w:free()
        w = TextWidget:new{
            text = clean,
            face = face,
            bold = bold,
            fgcolor = HEADER_FONT_COLOR,
            padding = 0,
        }
    end

    if slot then
        slot.widget:free()
        slot.widget = w
        slot.raw_text = raw_text
        slot.max_w = max_w
        slot.font_size = face.size
        slot.bold = bold
        slot.size = w:getSize()
        return slot
    end

    slot = {
        widget = w,
        raw_text = raw_text,
        max_w = max_w,
        font_size = face.size,
        bold = bold,
        size = w:getSize(),
    }
    slots[slot_idx] = slot
    return slot
end

local function trimUnusedSlots(cache, used_count)
    local slots = cache.text_slots
    for i = #slots, used_count + 1, -1 do
        if slots[i] and slots[i].widget then
            slots[i].widget:free()
        end
        slots[i] = nil
    end
end

local function getOrUpdateProgressBar(cache, width, height, pct, h_settings, pages, view)
    local markers = h_settings.chapter_markers
    local mode = h_settings.progress_bar_mode
    local read_hex = h_settings.progress_bar_read_color
    local unread_hex = h_settings.progress_bar_unread_color
    local marker_hex = h_settings.progress_bar_marker_color

    local pb = cache.progress_bar
    if not pb then
        pb = ProgressWidget:new{
            width = width,
            height = height,
            percentage = pct,
            ticks = nil,
            last = nil,
        }
        cache.progress_bar = pb
    end

    if cache.pb_h ~= height then
        pb:updateStyle(false, height)
        pb.tick_width = Screen:scaleBySize(2)
        cache.pb_h = height
    end
    pb.width = width
    if cache.pb_read ~= read_hex then
        pb.fillcolor = parseColorOrDefault(read_hex, DEFAULT_PB_COLORS.read)
        cache.pb_read = read_hex
    end
    if cache.pb_unread ~= unread_hex then
        pb.bgcolor = parseColorOrDefault(unread_hex, DEFAULT_PB_COLORS.unread)
        cache.pb_unread = unread_hex
    end
    if cache.pb_marker ~= marker_hex then
        pb.bordercolor = parseColorOrDefault(marker_hex, DEFAULT_PB_COLORS.marker)
        cache.pb_marker = marker_hex
    end

    local toc_mod = view.ui and view.ui.toc
    if mode == "book" and markers ~= "none" and toc_mod then
        if not toc_mod.toc and toc_mod.fillToc then
            toc_mod:fillToc()
        end
        local toc = toc_mod.toc
        if type(toc) == "table" and (cache.toc_table ~= toc or cache.toc_markers ~= markers or cache.toc_pages ~= pages) then
            local ticks = {}
            for i = 1, #toc do
                local item = toc[i]
                if markers == "all" or (markers == "main" and item.depth == 1) then
                    if type(item.page) == "number" and item.page > 0 and item.page <= pages then
                        ticks[#ticks + 1] = item.page
                    end
                end
            end
            cache.toc_ticks = ticks
            cache.toc_table = toc
            cache.toc_markers = markers
            cache.toc_pages = pages
        end
        if type(toc) == "table" and cache.toc_ticks and #cache.toc_ticks > 0 then
            pb.ticks = cache.toc_ticks
            pb.last = pages
        else
            pb.ticks = nil
            pb.last = nil
        end
    else
        pb.ticks = nil
        pb.last = nil
    end

    pb:setPercentage(pct)
    return pb
end

local function paintReadTicks(bb, bar_x, bar_y, width, height, pct, ticks, last, tick_width, color)
    if not ticks or pct <= 0 then
        return
    end
    local mirrored = BD.mirroredUILayout()
    local fill_edge = mirrored and floor(width * (1 - pct)) or ceil(width * pct)
    local half_tick = floor(tick_width / 2)
    for i = 1, #ticks do
        local tick_x = width * (ticks[i] / last)
        if mirrored then
            tick_x = width - tick_x
        end
        tick_x = floor(tick_x)
        local on_read
        if mirrored then
            on_read = (tick_x + half_tick) >= fill_edge
        else
            on_read = (tick_x + half_tick) < fill_edge
        end
        if on_read then
            bb:paintRect(bar_x + tick_x, bar_y, tick_width, height, color)
        end
    end
end

local function freeHeaderCache(view)
    if not view or not view._header_cache then
        return
    end
    local cache = view._header_cache
    local slots = cache.text_slots
    if slots then
        for i = 1, #slots do
            if slots[i] and slots[i].widget then
                slots[i].widget:free()
            end
        end
    end
    if cache.progress_bar then
        cache.progress_bar:free()
    end
    view._header_cache = nil
end

local function buildAndPaintHeader(view, bb, x, y, h_settings)
    local cache = ensureHeaderCache(view)

    local screen_width = Screen:getWidth()
    local font_size = h_settings.font_size
    local font_bold = h_settings.font_bold
    local top_padding = h_settings.header_top_margin
    local side_margin = h_settings.header_side_margin
    local pb_margin = h_settings.header_bottom_margin
    local show_pb = h_settings.show_progress_bar
    local pb_height = h_settings.progress_bar_height

    local gen_cache = cache.gen_cache
    for k in pairs(gen_cache) do
        gen_cache[k] = nil
    end

    local items = h_settings.items
    local group_texts = cache.group_texts
    local group_has_title = cache.group_has_title
    local group_count = 0
    local cur_items = cache.cur_items
    local cur_count = 0
    local cur_has_title = false
    local sep = h_settings.item_separator

    for i = 1, #items do
        local key = items[i]
        if HEADER_ITEMS[key] then
            if key == "spacer" then
                if cur_count > 0 then
                    group_count = group_count + 1
                    group_texts[group_count] = concat(cur_items, sep, 1, cur_count)
                    group_has_title[group_count] = cur_has_title
                    cur_count = 0
                    cur_has_title = false
                end
                group_count = group_count + 1
                group_texts[group_count] = false
                group_has_title[group_count] = false
            else
                local val = gen_cache[key]
                if val == nil then
                    local gen = GENERATORS[key]
                    if gen then
                        local ok, res = pcall(gen, view, h_settings)
                        val = (ok and res) or ""
                    else
                        val = ""
                    end
                    gen_cache[key] = val
                end
                if val ~= "" then
                    cur_count = cur_count + 1
                    cur_items[cur_count] = val
                    if key == "title" then
                        cur_has_title = true
                    end
                end
            end
        end
    end

    if cur_count > 0 then
        group_count = group_count + 1
        group_texts[group_count] = concat(cur_items, sep, 1, cur_count)
        group_has_title[group_count] = cur_has_title
    end

    for i = group_count + 1, #group_texts do
        group_texts[i] = nil
        group_has_title[i] = nil
    end
    for i = cur_count + 1, #cur_items do
        cur_items[i] = nil
    end

    local left_margin = side_margin
    local right_margin = side_margin
    if h_settings.follow_book_margins and view.document and view.document.getPageMargins then
        local pm = view.document:getPageMargins()
        if pm then
            left_margin = pm.left or side_margin
            right_margin = pm.right or side_margin
        end
    end
    local avail_width = max(0, screen_width - left_margin - right_margin)

    local face = Font:getFace(HEADER_FONT_FACE, font_size)
    local slot_idx = 0
    local total_text_w = 0
    local max_text_h = 0
    local spacer_count = 0
    local layout_tokens = cache.layout_tokens
    local token_count = 0

    for i = 1, group_count do
        local g_text = group_texts[i]
        if not g_text then
            spacer_count = spacer_count + 1
            token_count = token_count + 1
            layout_tokens[token_count] = "spacer"
        else
            local pct_limit = group_has_title[i] and max(10, h_settings.title_max_width - 5) or 48
            local max_w = floor(avail_width * pct_limit / 100)
            local slot = getOrCreateTextSlot(cache, slot_idx + 1, g_text, max_w, face, font_bold)
            if slot then
                slot_idx = slot_idx + 1
                total_text_w = total_text_w + slot.size.w
                if slot.size.h > max_text_h then
                    max_text_h = slot.size.h
                end
                token_count = token_count + 1
                layout_tokens[token_count] = slot
            end
        end
    end

    for i = token_count + 1, #layout_tokens do
        layout_tokens[i] = nil
    end
    trimUnusedSlots(cache, slot_idx)

    local draw_x = x + left_margin
    local spacer_w = spacer_count > 0 and max(0, (avail_width - total_text_w) / spacer_count) or 0
    for i = 1, token_count do
        local tok = layout_tokens[i]
        if tok == "spacer" then
            draw_x = draw_x + spacer_w
        else
            local draw_y = y + top_padding + floor((max_text_h - tok.size.h) / 2)
            tok.widget:paintTo(bb, floor(draw_x), draw_y)
            draw_x = draw_x + tok.size.w
        end
    end

    local total_h = max_text_h + top_padding

    if show_pb and avail_width > 0 then
        local footer = getFooter(view)
        local pageno = getCurrentPage(view)
        local pages = getPageCount(view)
        local pct = (footer and type(footer.percent_finished) == "number" and footer.percent_finished)
            or (pageno / pages)

        if h_settings.progress_bar_mode == "chapter" and view.ui and view.ui.toc then
            local done = view.ui.toc:getChapterPagesDone(pageno)
            local total = view.ui.toc:getChapterPageCount(pageno)
            if total and total > 0 then
                pct = (done and (done + 1) or pageno) / total
            end
        end

        pct = min(1, max(0, pct))

        local pb = getOrUpdateProgressBar(cache, avail_width, pb_height, pct, h_settings, pages, view)
        local pb_size = pb:getSize()
        local pb_actual_h = (pb_size and pb_size.h) or pb_height
        local bar_x = x + left_margin
        local bar_y = y + top_padding + max_text_h + pb_margin
        pb:paintTo(bb, bar_x, bar_y)
        paintReadTicks(bb, bar_x, bar_y, avail_width, pb_actual_h, pct, pb.ticks, pb.last, pb.tick_width, pb.bgcolor)
        total_h = total_h + pb_margin + pb_actual_h
    end

    cache.last_h = total_h
    return total_h
end

local _text_h_font_size = nil
local _text_h_font_bold = nil
local _text_h_value = nil

local function hasNonSpacerItem(items_list)
    for i = 1, #items_list do
        local key = items_list[i]
        if key ~= "spacer" and HEADER_ITEMS[key] then
            return true
        end
    end
    return false
end

local function getTextLineHeight(font_size, font_bold)
    if _text_h_value and _text_h_font_size == font_size and _text_h_font_bold == font_bold then
        return _text_h_value
    end
    local tw = TextWidget:new{
        text = " ",
        face = Font:getFace(HEADER_FONT_FACE, font_size),
        bold = font_bold,
        padding = 0,
    }
    local h = tw:getSize().h
    tw:free()
    _text_h_font_size = font_size
    _text_h_font_bold = font_bold
    _text_h_value = h
    return h
end

local function getReservedHeaderHeight()
    local h_settings = getHeaderSettings()
    if not h_settings.enabled then
        return 0
    end
    local has_text = hasNonSpacerItem(h_settings.items)
    local show_pb = h_settings.show_progress_bar
    if not has_text and not show_pb then
        return 0
    end
    local total_h = h_settings.header_top_margin
    if has_text then
        total_h = total_h + getTextLineHeight(h_settings.font_size, h_settings.font_bold)
    end
    if show_pb then
        total_h = total_h + h_settings.header_bottom_margin + Screen:scaleBySize(h_settings.progress_bar_height)
    end
    return total_h
end

local function saveHeaderSettings(settings, view)
    normalizeSettings(settings)
    _cached_settings = settings
    G_reader_settings:saveSetting("custom_header", settings)
    if view then
        freeHeaderCache(view)
    end
end

local _ReaderView_paintTo_orig = ReaderView.paintTo

ReaderView.paintTo = function(self, bb, x, y)
    if self._header_painting then
        return _ReaderView_paintTo_orig(self, bb, x, y)
    end
    self._header_painting = true
    local ok, err = pcall(_ReaderView_paintTo_orig, self, bb, x, y)
    self._header_painting = false
    if not ok then
        error(err)
    end

    local h_settings = getHeaderSettings()
    if not h_settings.enabled then
        return
    end

    buildAndPaintHeader(self, bb, x, y, h_settings)
end

local orig_ReaderView_onCloseDocument = ReaderView.onCloseDocument
ReaderView.onCloseDocument = function(self, ...)
    freeHeaderCache(self)
    if orig_ReaderView_onCloseDocument then
        return orig_ReaderView_onCloseDocument(self, ...)
    end
end

local orig_ReaderView_onCloseWidget = ReaderView.onCloseWidget
ReaderView.onCloseWidget = function(self, ...)
    freeHeaderCache(self)
    if orig_ReaderView_onCloseWidget then
        return orig_ReaderView_onCloseWidget(self, ...)
    end
end

local function dirtyHeaderStrip(view, item_a, item_b, item_c)
    local h_settings = getHeaderSettings()
    if not h_settings.enabled then
        return
    end
    local items = h_settings.items
    if not (hasItem(items, item_a)
            or (item_b and hasItem(items, item_b))
            or (item_c and hasItem(items, item_c))) then
        return
    end
    local top = UIManager:getTopmostVisibleWidget()
    if top and (top.covers_fullscreen or top.covers_header) then
        return
    end
    local dialog = view.dialog or (view.ui and view.ui.dialog)
    if dialog then
        local cache = view._header_cache
        local h = cache and cache.last_h
        if h and h > 0 then
            UIManager:setDirty(dialog, "ui", Geom:new{
                x = 0,
                y = 0,
                w = Screen:getWidth(),
                h = h,
            })
        else
            UIManager:setDirty(dialog, "ui")
        end
    end
end

local function hookHeaderEvent(method, item_a, item_b, item_c)
    local orig = ReaderView[method]
    ReaderView[method] = function(self, ...)
        local res
        if orig then
            res = orig(self, ...)
        end
        dirtyHeaderStrip(self, item_a, item_b, item_c)
        return res
    end
end

hookHeaderEvent("onFrontlightStateChanged", "frontlight", "frontlight_warmth", "time")
hookHeaderEvent("onCharging", "battery")
hookHeaderEvent("onNotCharging", "battery")
hookHeaderEvent("onResume", "time", "battery", "wifi")
hookHeaderEvent("onNetworkConnected", "wifi")
hookHeaderEvent("onNetworkDisconnected", "wifi")

local orig_CreDocument_setPageMargins = CreDocument.setPageMargins
CreDocument.setPageMargins = function(self, left, top, right, bottom)
    local header_h = getReservedHeaderHeight()
    self._header_reserved_h = header_h
    return orig_CreDocument_setPageMargins(self, left, top + header_h, right, bottom)
end

local orig_ReaderDogear_updateDogearOffset = ReaderDogear.updateDogearOffset
ReaderDogear.updateDogearOffset = function(self)
    orig_ReaderDogear_updateDogearOffset(self)
    if not self.ui.rolling or self.view.view_mode ~= "page" then
        return
    end
    local header_h = getReservedHeaderHeight()
    if header_h > 0 then
        self.dogear_y_offset = self.dogear_y_offset + header_h
        if self[1] then
            self[1].dimen.h = self.dogear_y_offset + self.dogear_size
            self.top_pad.width = self.dogear_y_offset
            self.vgroup:resetLayout()
        end
    end
end

-- Menu integration
local function refreshView(menu)
    if not (menu.ui and menu.ui.document) then
        return
    end
    if menu.ui.typeset and menu.ui.document._header_reserved_h ~= getReservedHeaderHeight() then
        menu.view.dogear:updateDogearOffset()
        menu.ui:handleEvent(Event:new("SetPageMargins", menu.ui.typeset.unscaled_margins))
    else
        UIManager:setDirty(menu.ui.dialog, "ui")
    end
end

local function applySetting(menu, s, menu_inst)
    saveHeaderSettings(s, menu.view)
    if menu_inst then
        menu_inst:updateItems()
    end
    refreshView(menu)
end

local function createColorItem(menu, key, default_hex, label_fmt, title_txt)
    return {
        text_func = function()
            return T(_(label_fmt), getHeaderSettings()[key])
        end,
        callback = function(menu_inst)
            local s = getHeaderSettings()
            local InputDialog = require("ui/widget/inputdialog")
            local dlg
            dlg = InputDialog:new{
                title = _(title_txt),
                input = s[key],
                input_hint = "#RRGGBB",
                buttons = {
                    {
                        {
                            text = _("Cancel"),
                            callback = function() UIManager:close(dlg) end,
                        },
                        {
                            text = _("Reset to default"),
                            callback = function()
                                s[key] = default_hex
                                applySetting(menu, s, menu_inst)
                                UIManager:close(dlg)
                            end,
                        },
                        {
                            text = _("Save"),
                            is_enter_default = true,
                            callback = function()
                                local raw = dlg:getInputText()
                                local txt = normalizeHexColor(raw)
                                if not txt then
                                    if raw and raw:match("%S") then
                                        local InfoMessage = require("ui/widget/infomessage")
                                        UIManager:show(InfoMessage:new{
                                            text = _("Invalid color format. Use #RGB or #RRGGBB."),
                                        })
                                    end
                                    return
                                end
                                s[key] = txt
                                applySetting(menu, s, menu_inst)
                                UIManager:close(dlg)
                            end,
                        },
                    },
                },
            }
            UIManager:show(dlg)
            dlg:onShowKeyboard()
        end,
        keep_menu_open = true,
    }
end

local function createToggleItem(menu, text_str, key, separator)
    return {
        text = _(text_str),
        separator = separator,
        check_callback_updates_menu = true,
        checked_func = function()
            return getHeaderSettings()[key] == true
        end,
        callback = function(menu_inst)
            local s = getHeaderSettings()
            s[key] = not s[key]
            applySetting(menu, s, menu_inst)
        end,
    }
end

local function createSpinItem(menu, opts)
    return {
        text_func = function()
            return T(_(opts.label), getHeaderSettings()[opts.key])
        end,
        enabled_func = opts.enabled_func,
        callback = function(menu_inst)
            local s = getHeaderSettings()
            local SpinWidget = require("ui/widget/spinwidget")
            local sw = SpinWidget:new{
                value = s[opts.key],
                value_min = opts.min,
                value_max = opts.max,
                value_step = opts.step or 1,
                value_hold_step = opts.hold_step or ((opts.step or 1) * 5),
                title_text = _(opts.title),
                info_text = opts.info and _(opts.info) or nil,
                ok_text = _(opts.ok_text or "Set value"),
                callback = function(spin)
                    s[opts.key] = spin.value
                    applySetting(menu, s, menu_inst)
                end,
            }
            UIManager:show(sw)
        end,
        keep_menu_open = true,
    }
end

local function createRadioItem(menu, text_str, key, val)
    return {
        text = _(text_str),
        check_callback_updates_menu = true,
        checked_func = function()
            return getHeaderSettings()[key] == val
        end,
        callback = function(menu_inst)
            local s = getHeaderSettings()
            s[key] = val
            applySetting(menu, s, menu_inst)
        end,
    }
end

local function makeItemToggle(menu, key, label)
    return {
        text = label,
        check_callback_updates_menu = true,
        checked_func = function()
            return hasItem(getHeaderSettings().items, key)
        end,
        callback = function(menu_inst)
            local s = getHeaderSettings()
            toggleItem(s.items, key)
            applySetting(menu, s, menu_inst)
        end,
    }
end

local function createItemsSelector(menu)
    local sub = {}
    for i = 1, #ITEMS_ORDER do
        local key = ITEMS_ORDER[i]
        local meta = HEADER_ITEMS[key]
        if key == "spacer" then
            sub[#sub + 1] = {
                text_func = function()
                    local s = getHeaderSettings()
                    local cnt = 0
                    for j = 1, #s.items do
                        if s.items[j] == "spacer" then cnt = cnt + 1 end
                    end
                    return T(_("Dynamic filler (%1)"), cnt)
                end,
                sub_item_table = {
                    {
                        text = _("Add filler"),
                        keep_menu_open = true,
                        callback = function(menu_inst)
                            local s = getHeaderSettings()
                            s.items[#s.items + 1] = "spacer"
                            applySetting(menu, s, menu_inst)
                        end,
                    },
                    {
                        text = _("Remove last filler"),
                        keep_menu_open = true,
                        enabled_func = function()
                            return hasItem(getHeaderSettings().items, "spacer")
                        end,
                        callback = function(menu_inst)
                            local s = getHeaderSettings()
                            for j = #s.items, 1, -1 do
                                if s.items[j] == "spacer" then
                                    table.remove(s.items, j)
                                    break
                                end
                            end
                            applySetting(menu, s, menu_inst)
                        end,
                    },
                    {
                        text = _("Remove all fillers"),
                        keep_menu_open = true,
                        enabled_func = function()
                            return hasItem(getHeaderSettings().items, "spacer")
                        end,
                        callback = function(menu_inst)
                            local s = getHeaderSettings()
                            local kept = {}
                            for j = 1, #s.items do
                                if s.items[j] ~= "spacer" then
                                    kept[#kept + 1] = s.items[j]
                                end
                            end
                            s.items = kept
                            applySetting(menu, s, menu_inst)
                        end,
                    },
                },
            }
        elseif meta.has_icon or key == "title" or key == "author" or key == "wifi" then
            local item_sub = { makeItemToggle(menu, key, _("Enable/disable item")) }
            if meta.has_icon then
                item_sub[#item_sub + 1] = {
                    text = key == "percentage" and _("Hide brackets") or _("Hide icon"),
                    separator = true,
                    check_callback_updates_menu = true,
                    checked_func = function()
                        return getHeaderSettings().hide_icons[key] == true
                    end,
                    callback = function(menu_inst)
                        local s = getHeaderSettings()
                        s.hide_icons[key] = not s.hide_icons[key]
                        applySetting(menu, s, menu_inst)
                    end,
                }
            elseif key == "title" then
                item_sub[#item_sub + 1] = createSpinItem(menu, {
                    key = "title_max_width",
                    label = "Max width: %1%",
                    title = "Maximum title width (% of original)",
                    ok_text = "Set width",
                    min = 10,
                    max = 100,
                    step = 1,
                    hold_step = 5,
                })
            elseif key == "author" then
                item_sub[#item_sub + 1] = createSpinItem(menu, {
                    key = "author_max_count",
                    label = "Max authors: %1",
                    title = "Maximum number of authors to display",
                    info = "If the book has more authors than this number, the rest will be replaced with 'et al.'",
                    ok_text = "Set count",
                    min = 1,
                    max = 10,
                    step = 1,
                    hold_step = 1,
                })
            elseif key == "wifi" then
                item_sub[#item_sub + 1] = createToggleItem(menu, "Show icon only when on", "wifi_on_only", true)
            end
            sub[#sub + 1] = {
                text = meta.name,
                checked_func = function()
                    return hasItem(getHeaderSettings().items, key)
                end,
                sub_item_table = item_sub,
            }
        else
            sub[#sub + 1] = makeItemToggle(menu, key, meta.name)
        end
    end

    return {
        text_func = function()
            return T(_("Header items (%1)"), #getHeaderSettings().items)
        end,
        sub_item_table = sub,
    }
end

local function createReorderMenu(menu)
    return {
        text = _("Arrange items"),
        keep_menu_open = true,
        enabled_func = function()
            return #getHeaderSettings().items > 1
        end,
        callback = function()
            local SortWidget = require("ui/widget/sortwidget")
            local s = getHeaderSettings()
            local item_table = {}
            for i = 1, #s.items do
                local key = s.items[i]
                local meta = HEADER_ITEMS[key]
                if meta then
                    item_table[#item_table + 1] = { text = meta.name, label = key }
                end
            end
            UIManager:show(SortWidget:new{
                title = _("Arrange header items"),
                item_table = item_table,
                callback = function()
                    local new_items = {}
                    for i = 1, #item_table do
                        new_items[i] = item_table[i].label
                    end
                    s.items = new_items
                    applySetting(menu, s)
                end,
            })
        end,
    }
end

local function createSeparatorStyleSelector(menu)
    local sep_items = {}
    for i = 1, #SEPARATOR_STYLES do
        local style = SEPARATOR_STYLES[i]
        sep_items[#sep_items + 1] = {
            text_func = function()
                if style == "  " then
                    return _("Double space")
                elseif style == "custom" then
                    return T(_("Custom: '%1'"), getHeaderSettings().custom_separator)
                end
                return style
            end,
            check_callback_updates_menu = true,
            checked_func = function()
                return getHeaderSettings().separator_style == i
            end,
            callback = function(menu_inst)
                local s = getHeaderSettings()
                s.separator_style = i
                applySetting(menu, s, menu_inst)
            end,
        }
    end
    sep_items[#sep_items + 1] = {
        text_func = function()
            return T(_("Edit custom separator: '%1'"), getHeaderSettings().custom_separator)
        end,
        separator = true,
        keep_menu_open = true,
        callback = function(menu_inst)
            local s = getHeaderSettings()
            local InputDialog = require("ui/widget/inputdialog")
            local dlg
            dlg = InputDialog:new{
                title = _("Enter custom separator"),
                input = s.custom_separator,
                buttons = {
                    {
                        {
                            text = _("Cancel"),
                            id = "close",
                            callback = function() UIManager:close(dlg) end,
                        },
                        {
                            text = _("Set separator"),
                            is_enter_default = true,
                            callback = function()
                                s.custom_separator = dlg:getInputText() or ""
                                UIManager:close(dlg)
                                applySetting(menu, s, menu_inst)
                            end,
                        },
                    },
                },
            }
            UIManager:show(dlg)
            dlg:onShowKeyboard()
        end,
    }
    return {
        text = _("Separator style"),
        sub_item_table = sep_items,
    }
end

local orig_ReaderMenu_setUpdateItemTable = ReaderMenu.setUpdateItemTable

function ReaderMenu:setUpdateItemTable()
    local menu_order = require("ui/elements/reader_menu_order")

    if not hasItem(menu_order.setting, "header_toggle") then
        table.insert(menu_order.setting, "----------------------------")
        table.insert(menu_order.setting, "header_toggle")
        table.insert(menu_order.setting, "header_settings")
    end

    self.menu_items.header_toggle = createToggleItem(self, "Show header", "enabled")

    self.menu_items.header_settings = {
        text = _("Header"),
        sub_item_table = {
            createItemsSelector(self),
            createReorderMenu(self),
            createSeparatorStyleSelector(self),
            {
                text = _("Font settings"),
                separator = true,
                sub_item_table = {
                    createSpinItem(self, {
                        key = "font_size",
                        label = "Font size: %1",
                        title = "Header font size",
                        ok_text = "Set size",
                        min = 8,
                        max = 36,
                        step = 1,
                        hold_step = 2,
                    }),
                    createToggleItem(self, "Bold font", "font_bold"),
                },
            },
            {
                text = _("Margins"),
                separator = true,
                sub_item_table = {
                    createSpinItem(self, {
                        key = "header_top_margin",
                        label = "Top margin: %1",
                        title = "Header top margin",
                        ok_text = "Set margin",
                        min = 0,
                        max = 20,
                        step = 1,
                        hold_step = 2,
                    }),
                    createToggleItem(self, "Follow book margins", "follow_book_margins"),
                    createSpinItem(self, {
                        key = "header_side_margin",
                        label = "Side margins: %1",
                        title = "Header side margins (left & right)",
                        ok_text = "Set margins",
                        min = 0,
                        max = 50,
                        step = 1,
                        hold_step = 5,
                        enabled_func = function()
                            return not getHeaderSettings().follow_book_margins
                        end,
                    }),
                    createSpinItem(self, {
                        key = "header_bottom_margin",
                        label = "Progress bar top margin: %1",
                        title = "Margin between items and progress bar",
                        ok_text = "Set margin",
                        min = 0,
                        max = 20,
                        step = 1,
                        hold_step = 2,
                    }),
                },
            },
            {
                text = _("Progress bar"),
                separator = true,
                sub_item_table = {
                    createToggleItem(self, "Show progress bar", "show_progress_bar"),
                    createSpinItem(self, {
                        key = "progress_bar_height",
                        label = "Bar height: %1",
                        title = "Progress bar height",
                        ok_text = "Set height",
                        min = 1,
                        max = 20,
                        step = 1,
                        hold_step = 2,
                        enabled_func = function()
                            return getHeaderSettings().show_progress_bar == true
                        end,
                    }),
                    {
                        text = _("Progress bar mode"),
                        enabled_func = function()
                            return getHeaderSettings().show_progress_bar == true
                        end,
                        sub_item_table = {
                            createRadioItem(self, "Whole book", "progress_bar_mode", "book"),
                            createRadioItem(self, "Current chapter", "progress_bar_mode", "chapter"),
                        },
                    },
                    {
                        text = _("Chapter markers"),
                        enabled_func = function()
                            local s = getHeaderSettings()
                            return s.show_progress_bar and s.progress_bar_mode == "book"
                        end,
                        sub_item_table = {
                            createRadioItem(self, "None", "chapter_markers", "none"),
                            createRadioItem(self, "Main chapters only", "chapter_markers", "main"),
                            createRadioItem(self, "All chapters", "chapter_markers", "all"),
                        },
                    },
                    {
                        text = _("Progress bar colors"),
                        enabled_func = function()
                            return getHeaderSettings().show_progress_bar == true
                        end,
                        sub_item_table = {
                            createColorItem(self, "progress_bar_read_color", DEFAULT_PB_COLORS.read, "Read portion: %1", "Hex color for read portion (#RRGGBB)"),
                            createColorItem(self, "progress_bar_unread_color", DEFAULT_PB_COLORS.unread, "Unread portion: %1", "Hex color for unread portion (#RRGGBB)"),
                            createColorItem(self, "progress_bar_marker_color", DEFAULT_PB_COLORS.marker, "Chapter marker: %1", "Hex color for chapter markers (#RRGGBB)"),
                            {
                                text = _("Reset all to default"),
                                separator = true,
                                keep_menu_open = true,
                                callback = function(menu_inst)
                                    local s = getHeaderSettings()
                                    s.progress_bar_read_color = DEFAULT_PB_COLORS.read
                                    s.progress_bar_unread_color = DEFAULT_PB_COLORS.unread
                                    s.progress_bar_marker_color = DEFAULT_PB_COLORS.marker
                                    applySetting(self, s, menu_inst)
                                end,
                            },
                        },
                    },
                },
            },
        },
    }

    orig_ReaderMenu_setUpdateItemTable(self)
end
