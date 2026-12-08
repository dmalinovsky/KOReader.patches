-- Fast, LuaJIT-friendly top status bar for KOReader (Kaleido 3 tuned)
-- Based on patches by @oh1apps, @sebdelsol, and @mysiak

local Blitbuffer = require("ffi/blitbuffer")
local TextWidget = require("ui/widget/textwidget")
local CenterContainer = require("ui/widget/container/centercontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ProgressWidget = require("ui/widget/progresswidget")
local NetworkMgr = require("ui/network/manager")
local BD = require("ui/bidi")
local Geom = require("ui/geometry")
local Device = require("device")
local Font = require("ui/font")
local UIManager = require("ui/uimanager")
local util = require("util")
local datetime = require("datetime")
local Screen = Device.screen
local _ = require("gettext")
local T = require("ffi/util").template
local ReaderView = require("apps/reader/modules/readerview")
local ReaderMenu = require("apps/reader/modules/readermenu")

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
    if s.progress_bar_read_color == nil then s.progress_bar_read_color = DEFAULT_PB_COLORS.read end
    if s.progress_bar_unread_color == nil then s.progress_bar_unread_color = DEFAULT_PB_COLORS.unread end
    if s.progress_bar_marker_color == nil then s.progress_bar_marker_color = DEFAULT_PB_COLORS.marker end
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

local function validateHexColor(hex)
    if not hex or type(hex) ~= "string" then
        return false
    end
    return hex:match("^#%x%x%x$") or hex:match("^#%x%x%x%x%x%x$")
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

local function generate_percentage(self, h_settings)
    local pageno = self.state.page or 1
    local pages = (self.ui.doc_settings and self.ui.doc_settings.data and self.ui.doc_settings.data.doc_pages) or 1
    local pct = math.floor((pageno / pages) * 100 + 0.5)
    if h_settings.hide_icons["percentage"] then
        return pct .. "%"
    end
    return "(" .. pct .. "%)"
end

local function generate_page_progress(self, h_settings)
    local pageno = self.state.page or 1
    local pages = (self.ui.doc_settings and self.ui.doc_settings.data and self.ui.doc_settings.data.doc_pages) or 1
    return ("%d / %d"):format(pageno, pages)
end

local function generate_pages_left_book(self, h_settings)
    local pageno = self.state.page or 1
    local pages = (self.ui.doc_settings and self.ui.doc_settings.data and self.ui.doc_settings.data.doc_pages) or 1
    local remaining = pages - pageno
    if h_settings.hide_icons["pages_left_book"] then
        return ("%d / %d"):format(remaining, pages)
    end
    return ("→ %d / %d"):format(remaining, pages)
end

local function generate_pages_left(self, h_settings)
    local pageno = self.state.page or 1
    if self.ui.toc then
        local left = self.ui.toc:getChapterPagesLeft(pageno) or 0
        if h_settings.hide_icons["pages_left"] then
            return ("%d"):format(left)
        end
        return ("⇒ %d"):format(left)
    end
    return ""
end

local function generate_chapter_progress(self, h_settings)
    local pageno = self.state.page or 1
    if self.ui.toc then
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
    if self.ui.document and self.ui.statistics
            and type(self.ui.document.getTotalPagesLeft) == "function"
            and type(self.ui.statistics.getTimeForPages) == "function" then
        local pageno = self.state.page or 1
        local ok, left = pcall(self.ui.document.getTotalPagesLeft, self.ui.document, pageno)
        if ok and type(left) == "number" then
            local ok2, time_str = pcall(self.ui.statistics.getTimeForPages, self.ui.statistics, left)
            if ok2 and time_str then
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
    if self.ui.statistics and type(self.ui.statistics.getTimeForPages) == "function" then
        local pageno = self.state.page or 1
        local left
        if self.ui.toc and type(self.ui.toc.getChapterPagesLeft) == "function" then
            local ok, res = pcall(self.ui.toc.getChapterPagesLeft, self.ui.toc, pageno)
            if ok then left = res end
        end
        if not left and self.ui.document and type(self.ui.document.getTotalPagesLeft) == "function" then
            local ok, res = pcall(self.ui.document.getTotalPagesLeft, self.ui.document, pageno)
            if ok then left = res end
        end
        if type(left) == "number" then
            local ok, time_str = pcall(self.ui.statistics.getTimeForPages, self.ui.statistics, left)
            if ok and time_str then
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
    return self.ui.doc_props and self.ui.doc_props.display_title or ""
end

local function generate_author(self, h_settings)
    if not self.ui.doc_props then
        return ""
    end
    local author = self.ui.doc_props.authors or ""
    if author:find("\n", 1, true) then
        local authors_list = util.splitToArray(author, "\n")
        local nb_authors = #authors_list
        local max_count = h_settings.author_max_count or 2
        if nb_authors <= max_count then
            author = table.concat(authors_list, ", ")
        else
            local displayed = {}
            for i = 1, max_count do
                displayed[i] = authors_list[i]
            end
            author = table.concat(displayed, ", ") .. " et al."
        end
    end
    return author
end

local function generate_chapter(self, h_settings)
    if self.ui.toc then
        return self.ui.toc:getTocTitleByPage(self.state.page or 1) or ""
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
        local level = powerd:frontlightIntensity()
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

local function generate_mem_usage(self, h_settings)
    local now = os.time()
    self._header_cache = self._header_cache or {}
    local cache = self._header_cache
    if not cache.mem_time or (now - cache.mem_time >= 15) then
        local statm = io.open("/proc/self/statm", "r")
        if statm then
            local _, rss = statm:read("*number", "*number")
            statm:close()
            cache.mem_value = rss and (math.floor(rss * (4096 / 1048576)) .. " MiB") or ""
        else
            cache.mem_value = ""
        end
        cache.mem_time = now
    end
    return cache.mem_value
end

local function generate_bookmark_count(self, h_settings)
    if not self.ui.annotation then
        return ""
    end
    local count = self.ui.annotation:getNumberOfAnnotations()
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
        fitted = fitted:gsub("[\u{0020}\u{00A0}]+$", "") .. "…"
    end
    return BD.auto(fitted)
end

local function getOrCreateTextSlot(cache, slot_idx, fitted_str, face, bold)
    local slots = cache.text_slots
    local slot = slots[slot_idx]
    if not slot then
        local w = TextWidget:new{
            text = fitted_str,
            face = face,
            bold = bold,
            fgcolor = HEADER_FONT_COLOR,
            padding = 0,
        }
        slot = {
            widget = w,
            fitted = fitted_str,
            font_size = face.size,
            bold = bold,
            size = w:getSize(),
        }
        slots[slot_idx] = slot
        return slot
    end

    if slot.fitted ~= fitted_str or slot.font_size ~= face.size or slot.bold ~= bold then
        slot.widget:free()
        local w = TextWidget:new{
            text = fitted_str,
            face = face,
            bold = bold,
            fgcolor = HEADER_FONT_COLOR,
            padding = 0,
        }
        slot.widget = w
        slot.fitted = fitted_str
        slot.font_size = face.size
        slot.bold = bold
        slot.size = w:getSize()
    end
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
    local pb = cache.progress_bar
    local style_key = table.concat({
        width, height,
        h_settings.chapter_markers or "none",
        h_settings.progress_bar_mode or "book",
        h_settings.progress_bar_read_color or DEFAULT_PB_COLORS.read,
        h_settings.progress_bar_unread_color or DEFAULT_PB_COLORS.unread,
        h_settings.progress_bar_marker_color or DEFAULT_PB_COLORS.marker,
    }, "|")

    if not pb or cache.pb_style_key ~= style_key then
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
        pb.fillcolor = Blitbuffer.colorFromString(h_settings.progress_bar_read_color or DEFAULT_PB_COLORS.read)
        pb.bgcolor = Blitbuffer.colorFromString(h_settings.progress_bar_unread_color or DEFAULT_PB_COLORS.unread)
        pb.bordercolor = Blitbuffer.colorFromString(h_settings.progress_bar_marker_color or DEFAULT_PB_COLORS.marker)
        cache.progress_bar = pb
        cache.pb_style_key = style_key
        cache.toc_cache_key = nil
    end

    local mode = h_settings.progress_bar_mode or "book"
    local markers = h_settings.chapter_markers or "none"
    if mode == "book" and markers ~= "none" and view.ui.document and view.ui.document.getToc then
        local ok, toc = pcall(view.ui.document.getToc, view.ui.document)
        local toc_count = (ok and type(toc) == "table") and #toc or 0
        local toc_key = table.concat({ markers, pages, toc_count }, ":")
        if cache.toc_cache_key ~= toc_key then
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
            cache.toc_cache_key = toc_key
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

local function buildAndPaintHeader(view, bb, x, y, h_settings)
    view._header_cache = view._header_cache or { text_slots = {} }
    local cache = view._header_cache
    cache.text_slots = cache.text_slots or {}

    local screen_width = Screen:getWidth()
    local font_size = h_settings.font_size or 14
    local font_bold = h_settings.font_bold or false
    local top_padding = h_settings.header_top_margin or 2
    local side_margin = h_settings.header_side_margin or 10
    local pb_margin = h_settings.header_bottom_margin or 2
    local show_pb = h_settings.show_progress_bar
    local pb_height = h_settings.progress_bar_height or 4

    local gen_cache = {}
    for i = 1, #h_settings.items do
        local key = h_settings.items[i]
        local meta = HEADER_ITEMS[key]
        if meta and not meta.is_spacer and gen_cache[key] == nil then
            local gen = GENERATORS[key]
            if gen then
                local ok, val = pcall(gen, view, h_settings)
                gen_cache[key] = (ok and val) or ""
            end
        end
    end

    local groups = {}
    local cur_items = {}
    local cur_has_title = false

    for i = 1, #h_settings.items do
        local key = h_settings.items[i]
        local meta = HEADER_ITEMS[key]
        if meta then
            if meta.is_spacer then
                if #cur_items > 0 then
                    groups[#groups + 1] = {
                        text = table.concat(cur_items, h_settings.item_separator),
                        has_title = cur_has_title,
                    }
                    cur_items = {}
                    cur_has_title = false
                end
                groups[#groups + 1] = "spacer"
            else
                local val = gen_cache[key] or ""
                if val ~= "" then
                    cur_items[#cur_items + 1] = val
                    if key == "title" then
                        cur_has_title = true
                    end
                end
            end
        end
    end

    if #cur_items > 0 then
        groups[#groups + 1] = {
            text = table.concat(cur_items, h_settings.item_separator),
            has_title = cur_has_title,
        }
    end

    local left_margin = side_margin
    local right_margin = side_margin
    if h_settings.follow_book_margins and view.document and view.document.getPageMargins then
        local pm = view.document:getPageMargins()
        left_margin = pm.left or side_margin
        right_margin = pm.right or side_margin
    end
    local avail_width = math.max(0, screen_width - left_margin - right_margin)

    local face = Font:getFace(HEADER_FONT_FACE, font_size)
    local slot_idx = 0
    local total_text_w = 0
    local max_text_h = 0
    local spacer_count = 0
    local layout_tokens = {}

    for i = 1, #groups do
        local g = groups[i]
        if g == "spacer" then
            spacer_count = spacer_count + 1
            layout_tokens[#layout_tokens + 1] = "spacer"
        else
            local pct_limit = 48
            if g.has_title then
                pct_limit = math.max(10, (h_settings.title_max_width or 100) - 5)
            end
            local max_w = math.floor(avail_width * pct_limit / 100)
            local fitted = fitText(g.text, max_w, face, font_bold)
            if fitted ~= "" then
                slot_idx = slot_idx + 1
                local slot = getOrCreateTextSlot(cache, slot_idx, fitted, face, font_bold)
                total_text_w = total_text_w + slot.size.w
                if slot.size.h > max_text_h then
                    max_text_h = slot.size.h
                end
                layout_tokens[#layout_tokens + 1] = slot.widget
            end
        end
    end

    trimUnusedSlots(cache, slot_idx)

    local horiz_children = {}
    if spacer_count > 0 then
        local spacer_w = math.max(0, (avail_width - total_text_w) / spacer_count)
        for i = 1, #layout_tokens do
            local tok = layout_tokens[i]
            if tok == "spacer" then
                horiz_children[#horiz_children + 1] = HorizontalSpan:new{ width = spacer_w }
            else
                horiz_children[#horiz_children + 1] = tok
            end
        end
    else
        for i = 1, #layout_tokens do
            horiz_children[#horiz_children + 1] = layout_tokens[i]
        end
        local rem = avail_width - total_text_w
        if rem > 0 then
            horiz_children[#horiz_children + 1] = HorizontalSpan:new{ width = rem }
        end
    end

    local vert_children = {
        VerticalSpan:new{ width = top_padding },
        HorizontalGroup:new(horiz_children),
    }
    local total_h = max_text_h + top_padding

    if show_pb and avail_width > 0 then
        local pct = 0
        local pageno = 1
        local pages = 1
        local mode = h_settings.progress_bar_mode or "book"

        if view.ui.view and view.ui.view.footer then
            local f = view.ui.view.footer
            pageno = (type(f.pageno) == "number" and f.pageno) or 1
            pages = (type(f.pages) == "number" and f.pages > 0 and f.pages) or 1
            pct = (type(f.percent_finished) == "number" and f.percent_finished) or (pageno / pages)
        else
            pageno = view.state.page or 1
            pages = (view.ui.doc_settings and view.ui.doc_settings.data and view.ui.doc_settings.data.doc_pages) or 1
            pct = pageno / pages
        end

        if mode == "chapter" and view.ui.toc then
            local done = view.ui.toc:getChapterPagesDone(pageno)
            local total = view.ui.toc:getChapterPageCount(pageno)
            if done and total and total > 0 then
                pct = (done + 1) / total
            end
        end

        local pb = getOrUpdateProgressBar(cache, avail_width, pb_height, pct, h_settings, pages, view)
        vert_children[#vert_children + 1] = VerticalSpan:new{ width = pb_margin }
        vert_children[#vert_children + 1] = HorizontalGroup:new{
            HorizontalSpan:new{ width = left_margin },
            pb,
            HorizontalSpan:new{ width = right_margin },
        }
        total_h = total_h + pb_margin + pb_height
    end

    local header = CenterContainer:new{
        dimen = Geom:new{ w = screen_width, h = total_h },
        VerticalGroup:new(vert_children),
    }
    header:paintTo(bb, x, y)
    return total_h
end

local function saveHeaderSettings(settings, view)
    normalizeSettings(settings)
    _cached_settings = settings
    G_reader_settings:saveSetting("custom_header", settings)
    if view then
        if view._header_cache and view._header_cache.text_slots then
            for i = 1, #view._header_cache.text_slots do
                local s = view._header_cache.text_slots[i]
                if s and s.widget then s.widget:free() end
            end
        end
        if view._header_cache and view._header_cache.progress_bar then
            view._header_cache.progress_bar:free()
        end
        view._header_cache = { text_slots = {} }
    end
end

local _ReaderView_paintTo_orig = ReaderView.paintTo

ReaderView.paintTo = function(self, bb, x, y)
    _ReaderView_paintTo_orig(self, bb, x, y)

    local h_settings = getHeaderSettings()
    if not h_settings.enabled then
        return
    end

    buildAndPaintHeader(self, bb, x, y, h_settings)
end

local orig_ReaderView_onCloseDocument = ReaderView.onCloseDocument
ReaderView.onCloseDocument = function(self, ...)
    if self._header_cache then
        local cache = self._header_cache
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
        self._header_cache = nil
    end
    if orig_ReaderView_onCloseDocument then
        return orig_ReaderView_onCloseDocument(self, ...)
    end
end

-- Menu integration
local orig_ReaderMenu_setUpdateItemTable = ReaderMenu.setUpdateItemTable

function ReaderMenu:setUpdateItemTable()
    local menu_order = require("ui/elements/reader_menu_order")
    local SortWidget = require("ui/widget/sortwidget")

    local function refreshView()
        if self.ui and self.ui.document then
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
                                    local txt = dlg:getInputText()
                                    if txt and txt ~= "" then
                                        if not validateHexColor(txt) then
                                            UIManager:show(require("ui/widget/infomessage"):new{
                                                text = _("Invalid color format. Use #RGB or #RRGGBB."),
                                            })
                                            return
                                        end
                                        s[key] = txt
                                        saveHeaderSettings(s, self.view)
                                        menu_inst:updateItems()
                                        refreshView()
                                        UIManager:close(dlg)
                                    end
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
                    or key == "mem_usage" or key == "bookmark_count" or key == "author")

                if has_icon_toggle or key == "title" then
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
                        return "Double space"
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
                                    s.custom_separator = dlg:getInputText()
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
