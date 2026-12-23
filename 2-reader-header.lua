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
local max = math.max
local min = math.min
local concat = table.concat

-- Available header items
local HEADER_ITEMS = {
    time = { name = T(_("Current time (%1)"), "⌚"), is_spacer = false },
    battery = { name = T(_("Battery percentage (%1)"), ""), is_spacer = false },
    wifi = { name = T(_("Wi-Fi status (%1)"), ""), is_spacer = false },
    percentage = { name = T(_("Progress percentage (%1)"), "%"), is_spacer = false },
    page_progress = { name = T(_("Current page (%1)"), "/"), is_spacer = false },
    pages_left_book = { name = T(_("Pages left in book (%1)"), "→"), is_spacer = false },
    pages_left = { name = T(_("Pages left in chapter (%1)"), "⇒"), is_spacer = false },
    chapter_progress = { name = T(_("Current page in chapter (%1)"), "//"), is_spacer = false },
    book_time_to_read = { name = T(_("Time left to finish book (%1)"), "⏳"), is_spacer = false },
    chapter_time_to_read = { name = T(_("Time left to finish chapter (%1)"), "⤻"), is_spacer = false },
    title = { name = _("Book title"), is_spacer = false },
    author = { name = _("Book author"), is_spacer = false },
    chapter = { name = _("Chapter title"), is_spacer = false },
    frontlight = { name = T(_("Brightness level (%1)"), "☼"), is_spacer = false },
    frontlight_warmth = { name = T(_("Warmth level (%1)"), "⊛"), is_spacer = false },
    mem_usage = { name = T(_("KOReader memory usage (%1)"), ""), is_spacer = false },
    bookmark_count = { name = T(_("Bookmark count (%1)"), "\u{F097}"), is_spacer = false },
    spacer = { name = _("Dynamic filler"), is_spacer = true },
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
    if not s.items then s.items = { "time", "battery", "spacer", "percentage" } end
    if not s.separator_style then s.separator_style = 1 end
    if s.custom_separator == nil then s.custom_separator = " - " end
    if SEPARATOR_STYLES[s.separator_style] == "custom" then
        s.item_separator = s.custom_separator
    else
        s.item_separator = SEPARATOR_STYLES[s.separator_style] or "  "
    end
    if s.enabled == nil then s.enabled = true end
    if s.show_progress_bar == nil then s.show_progress_bar = true end
    if s.progress_bar_height == nil then s.progress_bar_height = 4 end
    if s.progress_bar_mode == nil then s.progress_bar_mode = "book" end
    if s.chapter_markers == nil then s.chapter_markers = "none" end
    if s.font_size == nil then s.font_size = 14 end
    if s.font_bold == nil then s.font_bold = false end
    if s.hide_icons == nil then s.hide_icons = {} end
    if s.wifi_on_only == nil then s.wifi_on_only = false end
    if s.title_max_width == nil then s.title_max_width = 100 end
    if s.author_max_count == nil then s.author_max_count = 2 end
    if s.header_top_margin == nil then s.header_top_margin = 2 end
    if s.header_side_margin == nil then s.header_side_margin = 10 end
    if s.header_bottom_margin == nil then s.header_bottom_margin = 2 end
    if s.follow_book_margins == nil then s.follow_book_margins = false end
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

-- Generators
local function generate_time(self, h_settings)
    local time_string = datetime.secondsToHour(os.time(), G_reader_settings:isTrue("twelve_hour_clock")) or ""
    if time_string:match("^%d:") then
        time_string = "0" .. time_string
    end
    if h_settings.hide_icons["time"] then
        return time_string
    end
    return "⌚ " .. time_string
end

local function generate_battery(self, h_settings)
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

local function generate_wifi(self, h_settings)
    if NetworkMgr:isWifiOn() then
        return ""
    elseif h_settings.wifi_on_only then
        return ""
    end
    return ""
end

local function getPageCount(view)
    local footer = view.footer or (view.ui and view.ui.view and view.ui.view.footer)
    if footer and type(footer.pages) == "number" and footer.pages > 0 then
        return footer.pages
    end
    local doc = view.ui and view.ui.document
    if doc and type(doc.getPageCount) == "function" then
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

local function generate_percentage(self, h_settings)
    local pageno = (self.state and self.state.page) or 1
    local pages = getPageCount(self)
    local pct = min(100, max(0, floor((pageno / pages) * 100 + 0.5)))
    if h_settings.hide_icons["percentage"] then
        return pct .. "%"
    end
    return "(" .. pct .. "%)"
end

local function generate_page_progress(self, h_settings)
    local pageno = (self.state and self.state.page) or 1
    local pages = getPageCount(self)
    return ("%d / %d"):format(pageno, pages)
end

local function generate_pages_left_book(self, h_settings)
    local pageno = (self.state and self.state.page) or 1
    local pages = getPageCount(self)
    local remaining = max(0, pages - pageno)
    if h_settings.hide_icons["pages_left_book"] then
        return ("%d / %d"):format(remaining, pages)
    end
    return ("→ %d / %d"):format(remaining, pages)
end

local function generate_pages_left(self, h_settings)
    local pageno = (self.state and self.state.page) or 1
    if self.ui and self.ui.toc then
        local left = self.ui.toc:getChapterPagesLeft(pageno) or 0
        if h_settings.hide_icons["pages_left"] then
            return ("%d"):format(left)
        end
        return ("⇒ %d"):format(left)
    end
    return ""
end

local function generate_chapter_progress(self, h_settings)
    local pageno = (self.state and self.state.page) or 1
    if self.ui and self.ui.toc then
        local pages_done = (self.ui.toc:getChapterPagesDone(pageno) or 0) + 1
        local pages_chapter = self.ui.toc:getChapterPageCount(pageno) or 0
        if pages_chapter > 0 then
            if h_settings.hide_icons["chapter_progress"] then
                return ("%d / %d"):format(pages_done, pages_chapter)
            end
            return ("%d // %d"):format(pages_done, pages_chapter)
        end
    end
    return ""
end

local function generate_book_time_to_read(self, h_settings)
    local doc = self.ui and self.ui.document
    local stats = self.ui and self.ui.statistics
    if doc and stats
            and type(doc.getTotalPagesLeft) == "function"
            and type(stats.getTimeForPages) == "function" then
        local pageno = (self.state and self.state.page) or 1
        local left = doc:getTotalPagesLeft(pageno)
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

local function generate_chapter_time_to_read(self, h_settings)
    local stats = self.ui and self.ui.statistics
    if stats and type(stats.getTimeForPages) == "function" then
        local pageno = (self.state and self.state.page) or 1
        local left
        local toc = self.ui.toc
        if toc and type(toc.getChapterPagesLeft) == "function" then
            left = toc:getChapterPagesLeft(pageno)
        end
        local doc = self.ui.document
        if not left and doc and type(doc.getTotalPagesLeft) == "function" then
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

local function generate_title(self, h_settings)
    return self.ui and self.ui.doc_props and self.ui.doc_props.display_title or ""
end

local function generate_author(self, h_settings)
    if not self.ui or not self.ui.doc_props then
        return ""
    end
    local author = self.ui.doc_props.authors or ""
    if author:find("\n", 1, true) then
        local authors_list = util.splitToArray(author, "\n")
        local nb_authors = #authors_list
        local max_count = h_settings.author_max_count or 2
        if nb_authors <= max_count then
            author = concat(authors_list, ", ")
        else
            local displayed = {}
            for i = 1, max_count do
                displayed[i] = authors_list[i]
            end
            author = concat(displayed, ", ") .. " et al."
        end
    end
    return author
end

local function generate_chapter(self, h_settings)
    if self.ui and self.ui.toc then
        return self.ui.toc:getTocTitleByPage((self.state and self.state.page) or 1) or ""
    end
    return ""
end

local function generate_frontlight(self, h_settings)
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

local function generate_frontlight_warmth(self, h_settings)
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

local MEM_CACHE_TTL = time.s(15)

local function generate_mem_usage(self, h_settings)
    local now = time.now()
    self._header_cache = self._header_cache or { text_slots = {} }
    local cache = self._header_cache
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

local function generate_bookmark_count(self, h_settings)
    if not self.ui or not self.ui.annotation then
        return ""
    end
    local count = self.ui.annotation:getNumberOfAnnotations() or 0
    if h_settings.hide_icons["bookmark_count"] then
        return tostring(count)
    end
    return "\u{F097}" .. count
end

local GENERATORS = {
    time = generate_time,
    battery = generate_battery,
    wifi = generate_wifi,
    percentage = generate_percentage,
    page_progress = generate_page_progress,
    pages_left_book = generate_pages_left_book,
    pages_left = generate_pages_left,
    chapter_progress = generate_chapter_progress,
    book_time_to_read = generate_book_time_to_read,
    chapter_time_to_read = generate_chapter_time_to_read,
    title = generate_title,
    author = generate_author,
    chapter = generate_chapter,
    frontlight = generate_frontlight,
    frontlight_warmth = generate_frontlight_warmth,
    mem_usage = generate_mem_usage,
    bookmark_count = generate_bookmark_count,
}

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

local function fitText(raw_text, max_width, face, bold)
    if not raw_text or raw_text == "" or max_width <= 0 then
        return ""
    end
    local nbsp_text = raw_text:gsub(" ", "\u{00A0}")
    local tmp = TextWidget:new{
        text = nbsp_text,
        max_width = max_width,
        face = face,
        bold = bold,
        padding = 0,
    }
    local fitted, ellipsis = tmp:getFittedText()
    tmp:free()
    if ellipsis then
        fitted = trimTrailingSpaces(fitted) .. "…"
    end
    return BD.auto(fitted)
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

    local fitted = fitText(raw_text, max_w, face, bold)
    if fitted == "" then
        return nil
    end

    if not slot then
        local w = TextWidget:new{
            text = fitted,
            face = face,
            bold = bold,
            fgcolor = HEADER_FONT_COLOR,
            padding = 0,
        }
        slot = {
            widget = w,
            raw_text = raw_text,
            max_w = max_w,
            fitted = fitted,
            font_size = face.size,
            bold = bold,
            size = w:getSize(),
        }
        slots[slot_idx] = slot
        return slot
    end

    if slot.fitted ~= fitted or slot.font_size ~= face.size or slot.bold ~= bold then
        slot.widget:free()
        local w = TextWidget:new{
            text = fitted,
            face = face,
            bold = bold,
            fgcolor = HEADER_FONT_COLOR,
            padding = 0,
        }
        slot.widget = w
        slot.fitted = fitted
        slot.font_size = face.size
        slot.bold = bold
        slot.size = w:getSize()
    end
    slot.raw_text = raw_text
    slot.max_w = max_w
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
    local markers = h_settings.chapter_markers or "none"
    local mode = h_settings.progress_bar_mode or "book"
    local read_hex = h_settings.progress_bar_read_color or DEFAULT_PB_COLORS.read
    local unread_hex = h_settings.progress_bar_unread_color or DEFAULT_PB_COLORS.unread
    local marker_hex = h_settings.progress_bar_marker_color or DEFAULT_PB_COLORS.marker

    local pb = cache.progress_bar
    if not pb
        or cache.pb_w ~= width
        or cache.pb_h ~= height
        or cache.pb_markers ~= markers
        or cache.pb_mode ~= mode
        or cache.pb_read ~= read_hex
        or cache.pb_unread ~= unread_hex
        or cache.pb_marker ~= marker_hex
    then
        if pb then
            pb:free()
        end
        pb = ProgressWidget:new{
            width = width,
            height = height,
            percentage = pct,
            tick_width = Screen:scaleBySize(2),
            ticks = nil,
            last = nil,
        }
        pb:updateStyle(false, height)
        pb.tick_width = Screen:scaleBySize(2)
        pb.fillcolor = parseColorOrDefault(read_hex, DEFAULT_PB_COLORS.read)
        pb.bgcolor = parseColorOrDefault(unread_hex, DEFAULT_PB_COLORS.unread)
        pb.bordercolor = parseColorOrDefault(marker_hex, DEFAULT_PB_COLORS.marker)
        cache.progress_bar = pb
        cache.pb_w = width
        cache.pb_h = height
        cache.pb_markers = markers
        cache.pb_mode = mode
        cache.pb_read = read_hex
        cache.pb_unread = unread_hex
        cache.pb_marker = marker_hex
        cache.toc_doc = nil
    end

    local doc = view.ui and view.ui.document
    if mode == "book" and markers ~= "none" and doc and doc.getToc then
        if cache.toc_doc ~= doc or cache.toc_markers ~= markers or cache.toc_pages ~= pages then
            local ok, toc = pcall(doc.getToc, doc)
            local toc_count = (ok and type(toc) == "table") and #toc or 0
            local ticks = {}
            if toc_count > 0 then
                for i = 1, toc_count do
                    local item = toc[i]
                    if markers == "all" or (markers == "main" and item.depth == 1) then
                        if type(item.page) == "number" and item.page > 0 and item.page <= pages then
                            ticks[#ticks + 1] = item.page
                        end
                    end
                end
            end
            cache.toc_ticks = ticks
            cache.toc_last = pages
            cache.toc_doc = doc
            cache.toc_markers = markers
            cache.toc_pages = pages
        end
        if cache.toc_ticks and #cache.toc_ticks > 0 then
            pb.ticks = cache.toc_ticks
            pb.last = cache.toc_last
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
    else
        cache.text_slots = cache.text_slots or {}
        cache.gen_cache = cache.gen_cache or {}
        cache.group_texts = cache.group_texts or {}
        cache.group_has_title = cache.group_has_title or {}
        cache.cur_items = cache.cur_items or {}
        cache.layout_tokens = cache.layout_tokens or {}
    end
    return cache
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
    local font_size = h_settings.font_size or 14
    local font_bold = h_settings.font_bold or false
    local top_padding = h_settings.header_top_margin or 2
    local side_margin = h_settings.header_side_margin or 10
    local pb_margin = h_settings.header_bottom_margin or 2
    local show_pb = h_settings.show_progress_bar
    local pb_height = h_settings.progress_bar_height or 4

    local gen_cache = cache.gen_cache
    for k in pairs(gen_cache) do
        gen_cache[k] = nil
    end
    local items = h_settings.items
    for i = 1, #items do
        local key = items[i]
        local meta = HEADER_ITEMS[key]
        if meta and not meta.is_spacer and gen_cache[key] == nil then
            local gen = GENERATORS[key]
            if gen then
                local ok, val = pcall(gen, view, h_settings)
                gen_cache[key] = (ok and val) or ""
            end
        end
    end

    local group_texts = cache.group_texts
    local group_has_title = cache.group_has_title
    local group_count = 0
    local cur_items = cache.cur_items
    local cur_count = 0
    local cur_has_title = false
    local sep = h_settings.item_separator

    for i = 1, #items do
        local key = items[i]
        local meta = HEADER_ITEMS[key]
        if meta then
            if meta.is_spacer then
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
                local val = gen_cache[key] or ""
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
            local pct_limit = 48
            if group_has_title[i] then
                pct_limit = max(10, (h_settings.title_max_width or 100) - 5)
            end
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
        local pct = 0
        local pageno = 1
        local pages = 1
        local mode = h_settings.progress_bar_mode or "book"
        local footer = view.footer or (view.ui and view.ui.view and view.ui.view.footer)

        if footer then
            pageno = (type(footer.pageno) == "number" and footer.pageno) or 1
            pages = (type(footer.pages) == "number" and footer.pages > 0 and footer.pages) or getPageCount(view)
            pct = (type(footer.percent_finished) == "number" and footer.percent_finished) or (pageno / pages)
        else
            pageno = (view.state and view.state.page) or 1
            pages = getPageCount(view)
            pct = pageno / pages
        end

        if mode == "chapter" and view.ui and view.ui.toc then
            local done = view.ui.toc:getChapterPagesDone(pageno)
            local total = view.ui.toc:getChapterPageCount(pageno)
            if done and total and total > 0 then
                pct = (done + 1) / total
            end
        end

        if pct < 0 then
            pct = 0
        elseif pct > 1 then
            pct = 1
        end

        local pb = getOrUpdateProgressBar(cache, avail_width, pb_height, pct, h_settings, pages, view)
        local pb_size = pb:getSize()
        local pb_actual_h = (pb_size and pb_size.h) or pb_height
        pb:paintTo(bb, x + left_margin, y + top_padding + max_text_h + pb_margin)
        total_h = total_h + pb_margin + pb_actual_h
    end

    cache.last_h = total_h
    cache.last_w = screen_width
    return total_h
end

local _text_h_font_size = nil
local _text_h_font_bold = nil
local _text_h_value = nil

local function hasNonSpacerItem(items_list)
    for i = 1, #items_list do
        local meta = HEADER_ITEMS[items_list[i]]
        if meta and not meta.is_spacer then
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

local orig_ReaderView_onFrontlightStateChanged = ReaderView.onFrontlightStateChanged
ReaderView.onFrontlightStateChanged = function(self, ...)
    local res
    if orig_ReaderView_onFrontlightStateChanged then
        res = orig_ReaderView_onFrontlightStateChanged(self, ...)
    end
    dirtyHeaderStrip(self, "frontlight", "frontlight_warmth", "time")
    return res
end

local orig_ReaderView_onCharging = ReaderView.onCharging
ReaderView.onCharging = function(self, ...)
    local res
    if orig_ReaderView_onCharging then
        res = orig_ReaderView_onCharging(self, ...)
    end
    dirtyHeaderStrip(self, "battery")
    return res
end

local orig_ReaderView_onNotCharging = ReaderView.onNotCharging
ReaderView.onNotCharging = function(self, ...)
    local res
    if orig_ReaderView_onNotCharging then
        res = orig_ReaderView_onNotCharging(self, ...)
    end
    dirtyHeaderStrip(self, "battery")
    return res
end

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
local orig_ReaderMenu_setUpdateItemTable = ReaderMenu.setUpdateItemTable

function ReaderMenu:setUpdateItemTable()
    local menu_order = require("ui/elements/reader_menu_order")
    local SortWidget = require("ui/widget/sortwidget")

    local function refreshView()
        if not (self.ui and self.ui.document) then
            return
        end
        if self.ui.typeset and self.ui.document._header_reserved_h ~= getReservedHeaderHeight() then
            self.view.dogear:updateDogearOffset()
            self.ui:handleEvent(Event:new("SetPageMargins", self.ui.typeset.unscaled_margins))
        else
            UIManager:setDirty(self.ui.dialog, "ui")
        end
    end

    local function createColorItem(key, default_hex, label_fmt, title_txt)
        return {
            text_func = function()
                local s = getHeaderSettings()
                return T(_(label_fmt), s[key] or default_hex)
            end,
            callback = function(menu_inst)
                local s = getHeaderSettings()
                local InputDialog = require("ui/widget/inputdialog")
                local dlg
                dlg = InputDialog:new{
                    title = _(title_txt),
                    input = s[key] or default_hex,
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
                                    saveHeaderSettings(s, self.view)
                                    menu_inst:updateItems()
                                    refreshView()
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
                                            UIManager:show(require("ui/widget/infomessage"):new{
                                                text = _("Invalid color format. Use #RGB or #RRGGBB."),
                                            })
                                        end
                                        return
                                    end
                                    s[key] = txt
                                    saveHeaderSettings(s, self.view)
                                    menu_inst:updateItems()
                                    refreshView()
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

    local function createToggleItem(text_str, key)
        return {
            text = _(text_str),
            checked_func = function()
                return getHeaderSettings()[key] == true
            end,
            callback = function(menu_inst)
                local s = getHeaderSettings()
                s[key] = not s[key]
                saveHeaderSettings(s, self.view)
                menu_inst:updateItems()
                refreshView()
            end,
        }
    end

    local function createSpinItem(opts)
        return {
            text_func = function()
                local s = getHeaderSettings()
                return T(_(opts.label), s[opts.key] or opts.default)
            end,
            callback = function(menu_inst)
                local s = getHeaderSettings()
                local SpinWidget = require("ui/widget/spinwidget")
                local sw = SpinWidget:new{
                    value = s[opts.key] or opts.default,
                    value_min = opts.min,
                    value_max = opts.max,
                    value_step = opts.step or 1,
                    value_hold_step = opts.hold_step or ((opts.step or 1) * 5),
                    title_text = _(opts.title),
                    info_text = opts.info and _(opts.info) or nil,
                    ok_text = _(opts.ok_text or "Set value"),
                    callback = function(spin)
                        s[opts.key] = spin.value
                        saveHeaderSettings(s, self.view)
                        menu_inst:updateItems()
                        refreshView()
                    end,
                }
                UIManager:show(sw)
            end,
            keep_menu_open = true,
        }
    end

    local function createRadioItem(text_str, key, val)
        return {
            text = _(text_str),
            checked_func = function()
                return getHeaderSettings()[key] == val
            end,
            callback = function(menu_inst)
                local s = getHeaderSettings()
                s[key] = val
                saveHeaderSettings(s, self.view)
                menu_inst:updateItems()
                refreshView()
            end,
        }
    end

    local function createItemsSelector()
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
                                saveHeaderSettings(s, self.view)
                                menu_inst:updateItems()
                                refreshView()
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
                                saveHeaderSettings(s, self.view)
                                menu_inst:updateItems()
                                refreshView()
                            end,
                        },
                        {
                            text = _("Remove all fillers"),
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
                                saveHeaderSettings(s, self.view)
                                menu_inst:updateItems()
                                refreshView()
                            end,
                        },
                    },
                }
            else
                local has_icon_toggle = (key == "time" or key == "battery" or key == "percentage"
                    or key == "pages_left_book" or key == "pages_left" or key == "chapter_progress"
                    or key == "book_time_to_read" or key == "chapter_time_to_read"
                    or key == "frontlight" or key == "frontlight_warmth"
                    or key == "mem_usage" or key == "bookmark_count")

                if has_icon_toggle or key == "title" or key == "author" then
                    local item_sub = {
                        {
                            text = _("Enable/disable item"),
                            checked_func = function()
                                return hasItem(getHeaderSettings().items, key)
                            end,
                            callback = function(menu_inst)
                                local s = getHeaderSettings()
                                toggleItem(s.items, key)
                                saveHeaderSettings(s, self.view)
                                menu_inst:updateItems()
                                refreshView()
                            end,
                        },
                    }
                    if has_icon_toggle then
                        item_sub[#item_sub + 1] = {
                            text = key == "percentage" and _("Hide brackets") or _("Hide icon"),
                            separator = true,
                            checked_func = function()
                                return getHeaderSettings().hide_icons[key] == true
                            end,
                            callback = function(menu_inst)
                                local s = getHeaderSettings()
                                s.hide_icons[key] = not s.hide_icons[key]
                                saveHeaderSettings(s, self.view)
                                menu_inst:updateItems()
                                refreshView()
                            end,
                        }
                    end
                    if key == "title" then
                        item_sub[#item_sub + 1] = createSpinItem{
                            key = "title_max_width",
                            default = 100,
                            label = "Max width: %1%",
                            title = "Maximum title width (% of original)",
                            ok_text = "Set width",
                            min = 10,
                            max = 100,
                            step = 1,
                            hold_step = 5,
                        }
                    elseif key == "author" then
                        item_sub[#item_sub + 1] = createSpinItem{
                            key = "author_max_count",
                            default = 2,
                            label = "Max authors: %1",
                            title = "Maximum number of authors to display",
                            info = "If the book has more authors than this number, the rest will be replaced with 'et al.'",
                            ok_text = "Set count",
                            min = 1,
                            max = 10,
                            step = 1,
                            hold_step = 1,
                        }
                    end
                    sub[#sub + 1] = {
                        text = meta.name,
                        checked_func = function()
                            return hasItem(getHeaderSettings().items, key)
                        end,
                        sub_item_table = item_sub,
                    }
                elseif key == "wifi" then
                    sub[#sub + 1] = {
                        text = meta.name,
                        checked_func = function()
                            return hasItem(getHeaderSettings().items, key)
                        end,
                        sub_item_table = {
                            {
                                text = _("Enable/disable item"),
                                checked_func = function()
                                    return hasItem(getHeaderSettings().items, key)
                                end,
                                callback = function(menu_inst)
                                    local s = getHeaderSettings()
                                    toggleItem(s.items, key)
                                    saveHeaderSettings(s, self.view)
                                    menu_inst:updateItems()
                                    refreshView()
                                end,
                            },
                            (function()
                                local t = createToggleItem("Show icon only when on", "wifi_on_only")
                                t.separator = true
                                return t
                            end)(),
                        },
                    }
                else
                    sub[#sub + 1] = {
                        text = meta.name,
                        checked_func = function()
                            return hasItem(getHeaderSettings().items, key)
                        end,
                        callback = function(menu_inst)
                            local s = getHeaderSettings()
                            toggleItem(s.items, key)
                            saveHeaderSettings(s, self.view)
                            menu_inst:updateItems()
                            refreshView()
                        end,
                    }
                end
            end
        end

        return {
            text_func = function()
                return T(_("Header items (%1)"), #getHeaderSettings().items)
            end,
            sub_item_table = sub,
        }
    end

    local function createReorderMenu()
        return {
            text = _("Arrange items"),
            keep_menu_open = true,
            enabled_func = function()
                return #getHeaderSettings().items > 1
            end,
            callback = function()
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
                        saveHeaderSettings(s, self.view)
                        refreshView()
                    end,
                })
            end,
        }
    end

    local function createSeparatorStyleSelector()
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
                checked_func = function()
                    return getHeaderSettings().separator_style == i
                end,
                callback = function(menu_inst)
                    local s = getHeaderSettings()
                    s.separator_style = i
                    saveHeaderSettings(s, self.view)
                    menu_inst:updateItems()
                    refreshView()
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
                                    saveHeaderSettings(s, self.view)
                                    UIManager:close(dlg)
                                    menu_inst:updateItems()
                                    refreshView()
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

    if not hasItem(menu_order.setting, "header_toggle") then
        table.insert(menu_order.setting, "----------------------------")
        table.insert(menu_order.setting, "header_toggle")
        table.insert(menu_order.setting, "header_settings")
    end

    self.menu_items.header_toggle = {
        text = _("Show header"),
        checked_func = function()
            return getHeaderSettings().enabled == true
        end,
        callback = function(menu_inst)
            local s = getHeaderSettings()
            s.enabled = not s.enabled
            saveHeaderSettings(s, self.view)
            menu_inst:updateItems()
            refreshView()
        end,
    }

    self.menu_items.header_settings = {
        text = _("Header"),
        sub_item_table = {
            createItemsSelector(),
            createReorderMenu(),
            createSeparatorStyleSelector(),
            {
                text = _("Font settings"),
                separator = true,
                sub_item_table = {
                    createSpinItem{
                        key = "font_size",
                        default = 14,
                        label = "Font size: %1",
                        title = "Header font size",
                        ok_text = "Set size",
                        min = 8,
                        max = 36,
                        step = 1,
                        hold_step = 2,
                    },
                    createToggleItem("Bold font", "font_bold"),
                },
            },
            {
                text = _("Margins"),
                separator = true,
                sub_item_table = {
                    createSpinItem{
                        key = "header_top_margin",
                        default = 2,
                        label = "Top margin: %1",
                        title = "Header top margin",
                        ok_text = "Set margin",
                        min = 0,
                        max = 20,
                        step = 1,
                        hold_step = 2,
                    },
                    createToggleItem("Follow book margins", "follow_book_margins"),
                    (function()
                        local sp = createSpinItem{
                            key = "header_side_margin",
                            default = 10,
                            label = "Side margins: %1",
                            title = "Header side margins (left & right)",
                            ok_text = "Set margins",
                            min = 0,
                            max = 50,
                            step = 1,
                            hold_step = 5,
                        }
                        sp.enabled_func = function()
                            return not getHeaderSettings().follow_book_margins
                        end
                        return sp
                    end)(),
                    createSpinItem{
                        key = "header_bottom_margin",
                        default = 2,
                        label = "Progress bar top margin: %1",
                        title = "Margin between items and progress bar",
                        ok_text = "Set margin",
                        min = 0,
                        max = 20,
                        step = 1,
                        hold_step = 2,
                    },
                },
            },
            {
                text = _("Progress bar"),
                separator = true,
                sub_item_table = {
                    createToggleItem("Show progress bar", "show_progress_bar"),
                    (function()
                        local sp = createSpinItem{
                            key = "progress_bar_height",
                            default = 4,
                            label = "Bar height: %1",
                            title = "Progress bar height",
                            ok_text = "Set height",
                            min = 1,
                            max = 20,
                            step = 1,
                            hold_step = 2,
                        }
                        sp.enabled_func = function()
                            return getHeaderSettings().show_progress_bar == true
                        end
                        return sp
                    end)(),
                    {
                        text = _("Progress bar mode"),
                        enabled_func = function()
                            return getHeaderSettings().show_progress_bar == true
                        end,
                        sub_item_table = {
                            createRadioItem("Whole book", "progress_bar_mode", "book"),
                            createRadioItem("Current chapter", "progress_bar_mode", "chapter"),
                        },
                    },
                    {
                        text = _("Chapter markers"),
                        enabled_func = function()
                            local s = getHeaderSettings()
                            return s.show_progress_bar and (s.progress_bar_mode or "book") == "book"
                        end,
                        sub_item_table = {
                            createRadioItem("None", "chapter_markers", "none"),
                            createRadioItem("Main chapters only", "chapter_markers", "main"),
                            createRadioItem("All chapters", "chapter_markers", "all"),
                        },
                    },
                    {
                        text = _("Progress bar colors"),
                        enabled_func = function()
                            return getHeaderSettings().show_progress_bar == true
                        end,
                        sub_item_table = {
                            createColorItem("progress_bar_read_color", DEFAULT_PB_COLORS.read, "Read portion: %1", "Hex color for read portion (#RRGGBB)"),
                            createColorItem("progress_bar_unread_color", DEFAULT_PB_COLORS.unread, "Unread portion: %1", "Hex color for unread portion (#RRGGBB)"),
                            createColorItem("progress_bar_marker_color", DEFAULT_PB_COLORS.marker, "Chapter marker: %1", "Hex color for chapter markers (#RRGGBB)"),
                            {
                                text = _("Reset all to default"),
                                separator = true,
                                keep_menu_open = true,
                                callback = function(menu_inst)
                                    local s = getHeaderSettings()
                                    s.progress_bar_read_color = DEFAULT_PB_COLORS.read
                                    s.progress_bar_unread_color = DEFAULT_PB_COLORS.unread
                                    s.progress_bar_marker_color = DEFAULT_PB_COLORS.marker
                                    saveHeaderSettings(s, self.view)
                                    menu_inst:updateItems()
                                    refreshView()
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
