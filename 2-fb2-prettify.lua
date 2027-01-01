-- Prettify Russian typography (dashes, guillemets, ellipses, apostrophes,
-- spacing) and convert *** <p> separator lines to <subtitle> via Reader
-- Tools > Prettify FB2, plus manual Highlight > Convert to subtitle for
-- UTF-8 .fb2 and .fb2.zip.
local ReaderHighlight = require("apps/reader/modules/readerhighlight")
local ReaderMenu = require("apps/reader/modules/readermenu")
local UIManager = require("ui/uimanager")
local util = require("util")
local _ = require("gettext")

local HIGHLIGHT_ITEM_ID = "09_fb2_mark_subtitle"
local TOOLS_MENU_ID = "fb2_prettify"
local TOAST_TIMEOUT_S = 2
local DEFAULT_SUBTITLE_TEXT = "***"
local DEFAULT_SUBTITLE_CLOSE = ">" .. DEFAULT_SUBTITLE_TEXT .. "</subtitle>"

-- UTF-8 byte constants (ASCII-only source keeps file -i as text/plain)
local UTF8_NBSP = "\194\160"      -- U+00A0
local UTF8_LAQUO = "\194\171"     -- U+00AB <<
local UTF8_RAQUO = "\194\187"     -- U+00BB >>
local UTF8_NDASH = "\226\128\147" -- U+2013 en-dash
local UTF8_MDASH = "\226\128\148" -- U+2014 em-dash
local UTF8_RSQUO = "\226\128\153" -- U+2019 right single quote / typographic apostrophe
local UTF8_LDQUO = "\226\128\156" -- U+201C left double quote (closing nested in Russian)
local UTF8_RDQUO = "\226\128\157" -- U+201D right double quote
local UTF8_BDQUO = "\226\128\158" -- U+201E low-9 double quote (opening nested in Russian)
local UTF8_ELLIPSIS = "\226\128\166" -- U+2026 ellipsis

local INLINE_FORMAT_TAGS = {
    strong = true,
    emphasis = true,
    strikethrough = true,
    style = true,
    sub = true,
    sup = true,
    code = true,
}

local BLOCK_TEXT_TAGS = {
    p = true,
    v = true,
    subtitle = true,
    ["text-author"] = true,
}

local TYPO_ENTITIES = {
    quot = '"',
    ["#34"] = '"',
    ["#x22"] = '"',
    apos = "'",
    ["#39"] = "'",
    ["#x27"] = "'",
    rsquo = UTF8_RSQUO,
    ["#8217"] = UTF8_RSQUO,
    ["#x2019"] = UTF8_RSQUO,
    nbsp = UTF8_NBSP,
    ["#160"] = UTF8_NBSP,
    ["#xa0"] = UTF8_NBSP,
    mdash = UTF8_MDASH,
    ["#8212"] = UTF8_MDASH,
    ["#x2014"] = UTF8_MDASH,
    ndash = UTF8_NDASH,
    ["#8211"] = UTF8_NDASH,
    ["#x2013"] = UTF8_NDASH,
    hellip = UTF8_ELLIPSIS,
    ["#8230"] = UTF8_ELLIPSIS,
    ["#x2026"] = UTF8_ELLIPSIS,
    laquo = UTF8_LAQUO,
    ["#171"] = UTF8_LAQUO,
    ["#xab"] = UTF8_LAQUO,
    raquo = UTF8_RAQUO,
    ["#187"] = UTF8_RAQUO,
    ["#xbb"] = UTF8_RAQUO,
    bdquo = UTF8_BDQUO,
    ["#8222"] = UTF8_BDQUO,
    ["#x201e"] = UTF8_BDQUO,
    ldquo = UTF8_LDQUO,
    ["#8220"] = UTF8_LDQUO,
    ["#x201c"] = UTF8_LDQUO,
    rdquo = UTF8_RDQUO,
    ["#8221"] = UTF8_RDQUO,
    ["#x201d"] = UTF8_RDQUO,
}

local Archiver
local ConfirmBox
local InfoMessage
local InputDialog
local ffiutil
local logger

local function loadRuntimeDeps()
    if Archiver then
        return
    end
    Archiver = require("ffi/archiver")
    ConfirmBox = require("ui/widget/confirmbox")
    InfoMessage = require("ui/widget/infomessage")
    InputDialog = require("ui/widget/inputdialog")
    ffiutil = require("ffi/util")
    logger = require("logger")
end

local function getFb2Mode(doc)
    if not doc or type(doc.file) ~= "string" then
        return nil
    end
    local lower = doc.file:lower()
    if lower:sub(-8) == ".fb2.zip" then
        return "zip"
    elseif lower:sub(-4) == ".fb2" then
        return "plain"
    end
    return nil
end

local function trimSpaces(s)
    if not s or s == "" then
        return ""
    end
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    while s:sub(1, 2) == UTF8_NBSP do
        s = s:sub(3):gsub("^%s+", "")
    end
    while s:sub(-2) == UTF8_NBSP do
        s = s:sub(1, -3):gsub("%s+$", "")
    end
    return s
end

local function xmlEscape(s)
    return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

local function isUtf8Xml(xml)
    local b1, b2 = xml:byte(1, 2)
    if (b1 == 0xFF and b2 == 0xFE) or (b1 == 0xFE and b2 == 0xFF) then
        return false
    end
    local head = xml:sub(1, 512)
    local enc = head:match("<%?xml[^>]*encoding%s*=%s*[\"']([^\"']+)[\"']")
    if not enc then
        return true
    end
    return enc:lower():gsub("[%s_%-]", "") == "utf8"
end

-- Shared FB2 file / zip I/O
local function readFb2(filepath, mode)
    if mode == "plain" then
        local f, err = io.open(filepath, "rb")
        if not f then
            return nil, nil, err or "Failed to open FB2 file"
        end
        local content = f:read("*a")
        f:close()
        if not content then
            return nil, nil, "Failed to read FB2 file"
        end
        return content, nil
    end

    local reader = Archiver.Reader:new()
    if not reader:open(filepath) then
        return nil, nil, "Failed to open archive"
    end
    local entry_path, entry_index
    for entry in reader:iterate() do
        if entry.mode == "file" and entry.path:lower():sub(-4) == ".fb2" then
            entry_path = entry.path
            entry_index = entry.index
            break
        end
    end
    if not entry_path then
        reader:close()
        return nil, nil, "No .fb2 file found in archive"
    end
    local content = reader:extractToMemory(entry_index or entry_path)
    reader:close()
    if not content then
        return nil, nil, "Failed to extract .fb2 from archive"
    end
    return content, entry_path
end

local function writeFb2Atomic(filepath, mode, new_content, target_entry_path)
    local tmp_path = filepath .. ".prettify.tmp"
    if mode == "plain" then
        local f, err = io.open(tmp_path, "wb")
        if not f then
            return false, err or "Failed to create temporary file"
        end
        local ok_w, w_err = f:write(new_content)
        if ok_w then
            ffiutil.fsyncOpenedFile(f)
        end
        local ok_c, c_err = f:close()
        if not ok_w or not ok_c then
            os.remove(tmp_path)
            return false, w_err or c_err or "Failed to write temporary file"
        end
        local ok_mv, mv_err = os.rename(tmp_path, filepath)
        if not ok_mv then
            os.remove(tmp_path)
            return false, mv_err or "Failed to replace file"
        end
        ffiutil.fsyncDirectory(filepath)
        return true
    end

    local reader = Archiver.Reader:new()
    if not reader:open(filepath) then
        return false, "Failed to reopen archive"
    end
    local writer = Archiver.Writer:new()
    if not writer:open(tmp_path, "zip") then
        reader:close()
        return false, "Failed to create temporary archive"
    end
    local ok = writer:setZipCompression("deflate")
    local err_msg = not ok and "Failed to configure zip compression" or nil
    if ok then
        for entry in reader:iterate() do
            if entry.mode == "file" then
                local data = entry.path == target_entry_path
                    and new_content
                    or reader:extractToMemory(entry.index or entry.path)
                if not data then
                    ok, err_msg = false, "Failed to copy archive entry"
                    break
                end
                if not writer:addFileFromMemory(entry.path, data) then
                    ok, err_msg = false, "Failed to write archive entry"
                    break
                end
            end
        end
    end
    reader:close()
    writer:close()
    if ok then
        local f_tmp, f_err = io.open(tmp_path, "r+b")
        if not f_tmp then
            ok, err_msg = false, f_err or "Failed to verify temporary archive"
        else
            local size = f_tmp:seek("end") or 0
            if size <= 0 then
                ok, err_msg = false, "Temporary archive is empty"
            else
                ffiutil.fsyncOpenedFile(f_tmp)
            end
            f_tmp:close()
        end
    end
    if not ok then
        os.remove(tmp_path)
        return false, err_msg or "Failed to finalize archive"
    end
    local ok_mv, mv_err = os.rename(tmp_path, filepath)
    if not ok_mv then
        os.remove(tmp_path)
        return false, mv_err or "Failed to replace archive"
    end
    ffiutil.fsyncDirectory(filepath)
    return true
end

-- Convert matching <p>...</p> separator lines to <subtitle>
local function extractMatchingInner(inner)
    local text = inner
    if inner:find("<", 1, true) then
        local valid = true
        text = inner:gsub("<([^>]*)>", function(tag_body)
            local name = tag_body:match("^/?([%a][%w%-]*)$")
                or tag_body:match("^([%a][%w%-]*)%s")
            if not name or not INLINE_FORMAT_TAGS[name:lower()] then
                valid = false
            end
            return ""
        end)
        if not valid or text:find("<", 1, true) then
            return nil
        end
    end
    if text:find("&", 1, true) then
        text = util.htmlEntitiesToUtf8(text)
    end
    return trimSpaces(text)
end

local function isDefaultSubtitleText(text)
    if not text then
        return false
    end
    local len = #text
    if len < 3 or text:byte(1) ~= 0x2A or text:byte(len) ~= 0x2A then
        return false
    end
    local stars = 0
    local i = 1
    while i <= len do
        local b = text:byte(i)
        if b == 0x2A then -- '*'
            stars = stars + 1
            if stars > 3 then
                return false
            end
            i = i + 1
        elseif b == 0x20 or b == 0x09 or b == 0x0A or b == 0x0D then
            i = i + 1
        elseif b == 0xC2 and i + 1 <= len and text:byte(i + 1) == 0xA0 then -- UTF-8 NBSP
            i = i + 2
        else
            return false
        end
    end
    return stars == 3
end

-- Shared <body>...</body> XML walker (skips comments before <body>)
local function transformBodies(xml, process_body)
    local out = {}
    local pos = 1
    local len = #xml
    local total = 0

    while pos <= len do
        local body_start = xml:find("<body", pos, true)
        if not body_start then
            out[#out + 1] = xml:sub(pos)
            break
        end
        local cmt = xml:find("<!--", pos, true)
        if cmt and cmt < body_start then
            local close_cmt = xml:find("-->", cmt + 4, true)
            local next_pos = close_cmt and (close_cmt + 3) or (len + 1)
            out[#out + 1] = xml:sub(pos, next_pos - 1)
            pos = next_pos
        elseif not xml:find("^[>%s]", body_start + 5) then
            out[#out + 1] = xml:sub(pos, body_start + 4)
            pos = body_start + 5
        else
            local body_gt = xml:find(">", body_start + 5, true)
            local body_end = body_gt and xml:find("</body>", body_gt + 1, true)
            if not body_gt or not body_end then
                out[#out + 1] = xml:sub(pos)
                break
            end
            out[#out + 1] = xml:sub(pos, body_gt)
            total = total + process_body(xml, body_gt + 1, body_end, out)
            out[#out + 1] = "</body>"
            pos = body_end + 7
        end
    end

    if total == 0 then
        return xml, 0
    end
    return table.concat(out), total
end

local function rewriteSubtitleContent(xml, target)
    target = trimSpaces(target)
    if target == "" then
        return xml, 0
    end
    local escaped_target = xmlEscape(target)
    return transformBodies(xml, function(src, p, body_end, out)
        local changed = 0
        while p < body_end do
            local lt = src:find("<", p, true)
            if not lt or lt >= body_end then
                out[#out + 1] = src:sub(p, body_end - 1)
                break
            end
            if src:find("^<!%-%-", lt) then
                local close_cmt = src:find("-->", lt + 4, true)
                local next_pos = close_cmt and math.min(close_cmt + 3, body_end) or body_end
                out[#out + 1] = src:sub(p, next_pos - 1)
                p = next_pos
            elseif src:find("^<!%[CDATA%[", lt) then
                local close_cd = src:find("]]>", lt + 9, true)
                local next_pos = close_cd and math.min(close_cd + 3, body_end) or body_end
                out[#out + 1] = src:sub(p, next_pos - 1)
                p = next_pos
            elseif src:find("^<title[>%s]", lt) then
                local close_title = src:find("</title>", lt + 6, true)
                local next_pos = close_title and math.min(close_title + 8, body_end) or body_end
                out[#out + 1] = src:sub(p, next_pos - 1)
                p = next_pos
            elseif src:find("^<p[>%s]", lt) then
                local gt = src:find(">", lt + 2, true)
                if not gt or gt >= body_end then
                    out[#out + 1] = src:sub(p, body_end - 1)
                    break
                end
                local attrs = src:sub(lt + 2, gt - 1)
                local close_p = attrs:sub(-1) ~= "/" and src:find("</p>", gt + 1, true)
                if not close_p or close_p >= body_end then
                    out[#out + 1] = src:sub(p, gt)
                    p = gt + 1
                else
                    if extractMatchingInner(src:sub(gt + 1, close_p - 1)) == target then
                        out[#out + 1] = src:sub(p, lt - 1)
                        out[#out + 1] = "<subtitle"
                        out[#out + 1] = attrs
                        out[#out + 1] = ">"
                        out[#out + 1] = escaped_target
                        out[#out + 1] = "</subtitle>"
                        changed = changed + 1
                    else
                        out[#out + 1] = src:sub(p, close_p + 3)
                    end
                    p = close_p + 4
                end
            else
                out[#out + 1] = src:sub(p, lt)
                p = lt + 1
            end
        end
        return changed
    end)
end

-- Russian FB2 typography prettifier
local function resolveTypoEntity(ent)
    return TYPO_ENTITIES[ent:lower()]
end

local function decodeTypoEntities(s)
    if not s:find("&", 1, true) then
        return s
    end
    return (s:gsub("&([#xX%w]+);", resolveTypoEntity))
end

local function isUtf8LetterStart(s, pos)
    local b = s:byte(pos)
    if not b then
        return false
    end
    if b < 0x80 then
        return (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A)
    end
    if b == 0xC2 then
        return false
    end
    if b == 0xC3 then
        local b2 = s:byte(pos + 1)
        return b2 ~= nil and b2 ~= 0x97 and b2 ~= 0xB7
    end
    if b >= 0xC4 and b <= 0xDF then
        return true
    end
    if b == 0xE2 then
        return false
    end
    return b >= 0xE0
end

local function isLetterBefore(s, apos_pos)
    local i = apos_pos - 1
    if i < 1 then
        return false
    end
    local b = s:byte(i)
    if b < 0x80 then
        return (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A)
    end
    while i > 1 and s:byte(i) >= 0x80 and s:byte(i) < 0xC0 do
        i = i - 1
    end
    return isUtf8LetterStart(s, i)
end

local function isLetterAfter(s, apos_pos)
    return apos_pos < #s and isUtf8LetterStart(s, apos_pos + 1)
end

local function normalizeApostrophes(s)
    if not s:find("'", 1, true) then
        return s
    end
    local len = #s
    local i = 1
    local out = nil
    local last_emit = 1
    while i <= len do
        local p = s:find("'", i, true)
        if not p then
            break
        end
        if p > 1 and p < len and isLetterBefore(s, p) and isLetterAfter(s, p) then
            if not out then
                out = {}
            end
            if p > last_emit then
                out[#out + 1] = s:sub(last_emit, p - 1)
            end
            out[#out + 1] = UTF8_RSQUO
            last_emit = p + 1
        end
        i = p + 1
    end
    if not out then
        return s
    end
    if last_emit <= len then
        out[#out + 1] = s:sub(last_emit)
    end
    return table.concat(out)
end

local function splitBlockSegments(inner)
    local segs = {}
    local pos = 1
    local len = #inner
    local code_depth = 0

    while pos <= len do
        local lt = inner:find("<", pos, true)
        if not lt then
            segs[#segs + 1] = { text = inner:sub(pos), is_tag = false, skip = code_depth > 0 }
            break
        end
        if lt > pos then
            segs[#segs + 1] = { text = inner:sub(pos, lt - 1), is_tag = false, skip = code_depth > 0 }
        end
        if inner:find("^<!%-%-", lt) then
            local close_cmt = inner:find("-->", lt + 4, true)
            local next_pos = close_cmt and (close_cmt + 3) or (len + 1)
            segs[#segs + 1] = { text = inner:sub(lt, next_pos - 1), is_tag = true }
            pos = next_pos
        elseif inner:find("^<!%[CDATA%[", lt) then
            local close_cd = inner:find("]]>", lt + 9, true)
            local next_pos = close_cd and (close_cd + 3) or (len + 1)
            segs[#segs + 1] = { text = inner:sub(lt, next_pos - 1), is_tag = true, is_cdata = true }
            pos = next_pos
        else
            local gt = inner:find(">", lt + 1, true)
            if not gt then
                segs[#segs + 1] = { text = inner:sub(lt), is_tag = true }
                break
            end
            local tag_text = inner:sub(lt, gt)
            local slash, tag_name = tag_text:match("^<(/?)([%a][%w%-]*)")
            if tag_name and tag_name:lower() == "code" then
                if slash == "/" then
                    if code_depth > 0 then
                        code_depth = code_depth - 1
                    end
                elseif tag_text:sub(-2, -2) ~= "/" then
                    code_depth = code_depth + 1
                end
            end
            segs[#segs + 1] = { text = tag_text, is_tag = true }
            pos = gt + 1
        end
    end
    return segs
end

local function isOpeningPrevChar(ch)
    if ch == nil or ch == " " or ch == UTF8_NBSP
        or ch == "(" or ch == "[" or ch == "-"
        or ch == UTF8_NDASH or ch == UTF8_MDASH
        or ch == UTF8_LAQUO or ch == UTF8_BDQUO
        or ch == UTF8_LDQUO or ch == '"'
    then
        return true
    end
    return false
end

local function isNonOpeningNextChar(ch)
    if ch == nil or ch == " " or ch == UTF8_NBSP
        or ch == UTF8_RAQUO or ch == UTF8_RDQUO or ch == UTF8_LDQUO
    then
        return true
    end
    return #ch == 1 and ch:find("^[%.,;:!?%)%]]") ~= nil
end

local function prevCharAcrossSegs(segs, seg_idx, byte_pos)
    local s = segs[seg_idx].text
    local i = byte_pos - 1
    while true do
        if i >= 1 then
            local b = s:byte(i)
            if b < 0x80 then
                return s:sub(i, i)
            end
            local start = i
            while start > 1 and s:byte(start) >= 0x80 and s:byte(start) < 0xC0 do
                start = start - 1
            end
            return s:sub(start, i)
        end
        seg_idx = seg_idx - 1
        while seg_idx >= 1 and segs[seg_idx].is_tag do
            seg_idx = seg_idx - 1
        end
        if seg_idx < 1 then
            return nil
        end
        if segs[seg_idx].skip then
            return "a"
        end
        s = segs[seg_idx].text
        i = #s
    end
end

local function nextCharAcrossSegs(segs, seg_idx, byte_after)
    local s = segs[seg_idx].text
    local i = byte_after
    while true do
        if i <= #s then
            local b = s:byte(i)
            if b < 0x80 then
                return s:sub(i, i)
            elseif b >= 0xF0 then
                return s:sub(i, i + 3)
            elseif b >= 0xE0 then
                return s:sub(i, i + 2)
            elseif b >= 0xC0 then
                return s:sub(i, i + 1)
            end
            return s:sub(i, i)
        end
        seg_idx = seg_idx + 1
        while seg_idx <= #segs and segs[seg_idx].is_tag do
            seg_idx = seg_idx + 1
        end
        if seg_idx > #segs then
            return nil
        end
        if segs[seg_idx].skip then
            return "a"
        end
        s = segs[seg_idx].text
        i = 1
    end
end

local function hasNestedGuillemetCandidate(s)
    local p1 = s:find(UTF8_LAQUO, 1, true)
    return p1 ~= nil and s:find(UTF8_LAQUO, p1 + 2, true) ~= nil
end

local function prettifyQuotes(segs)
    local has_convertible = false
    local laquo_count = 0
    for seg_idx = 1, #segs do
        local seg = segs[seg_idx]
        if not seg.is_tag and not seg.skip then
            local s = seg.text
            if s:find('"', 1, true) or s:find(UTF8_RDQUO, 1, true) then
                has_convertible = true
                break
            end
            local p1 = s:find(UTF8_LAQUO, 1, true)
            if p1 then
                laquo_count = laquo_count + 1
                if laquo_count >= 2 or s:find(UTF8_LAQUO, p1 + 2, true) then
                    has_convertible = true
                    break
                end
            end
        end
    end
    if not has_convertible then
        return
    end

    local tokens = {}
    for seg_idx = 1, #segs do
        local seg = segs[seg_idx]
        if not seg.is_tag and not seg.skip then
            local s = seg.text
            local i = 1
            local len = #s
            while i <= len do
                local b = s:byte(i)
                if b == 0x22 then -- '"'
                    tokens[#tokens + 1] = { seg = seg_idx, s = i, e = i, kind = "straight" }
                    i = i + 1
                elseif b == 0xC2 and i + 1 <= len then
                    local b2 = s:byte(i + 1)
                    if b2 == 0xAB then
                        tokens[#tokens + 1] = { seg = seg_idx, s = i, e = i + 1, kind = "laquo" }
                    elseif b2 == 0xBB then
                        tokens[#tokens + 1] = { seg = seg_idx, s = i, e = i + 1, kind = "raquo" }
                    end
                    i = i + 2
                elseif b == 0xE2 and i + 2 <= len and s:byte(i + 1) == 0x80 then
                    local b3 = s:byte(i + 2)
                    if b3 == 0x9C then
                        tokens[#tokens + 1] = { seg = seg_idx, s = i, e = i + 2, kind = "ldquo" }
                    elseif b3 == 0x9D then
                        tokens[#tokens + 1] = { seg = seg_idx, s = i, e = i + 2, kind = "rdquo" }
                    elseif b3 == 0x9E then
                        tokens[#tokens + 1] = { seg = seg_idx, s = i, e = i + 2, kind = "bdquo" }
                    end
                    i = i + 3
                else
                    i = i + 1
                end
            end
        end
    end

    if #tokens == 0 then
        return
    end

    local stack = {}
    local guillemet_stack = {}
    local outer_frame = nil
    local bdquo_depth = 0
    local replacements = {}
    local has_replacements = false

    local function commitPendingInner(frame)
        local pending = frame.pending
        if not pending then
            return
        end
        for i = 1, #pending do
            local pair = pending[i]
            replacements[pair[1]] = UTF8_BDQUO
            replacements[pair[2]] = UTF8_LDQUO
        end
        has_replacements = true
    end

    local function pushOpenQuote(idx)
        local depth = #guillemet_stack + #stack
        local entry = { idx = idx, depth = depth }
        stack[#stack + 1] = entry
        if depth == 0 then
            outer_frame = entry
        end
    end

    local function closeTopQuote(close_idx)
        local open_entry = stack[#stack]
        stack[#stack] = nil
        local is_outer = open_entry.depth == 0
        replacements[open_entry.idx] = is_outer and UTF8_LAQUO or UTF8_BDQUO
        replacements[close_idx] = is_outer and UTF8_RAQUO or UTF8_LDQUO
        has_replacements = true
        if is_outer then
            commitPendingInner(open_entry)
            outer_frame = nil
        end
    end

    for t = 1, #tokens do
        local tok = tokens[t]
        local kind = tok.kind
        if kind == "laquo" then
            local depth = #guillemet_stack + #stack
            local entry = { idx = t, depth = depth, outer_frame = depth > 0 and outer_frame or nil }
            guillemet_stack[#guillemet_stack + 1] = entry
            if depth == 0 then
                outer_frame = entry
            end
        elseif kind == "raquo" then
            if #guillemet_stack > 0 then
                local open_entry = guillemet_stack[#guillemet_stack]
                guillemet_stack[#guillemet_stack] = nil
                if open_entry.depth == 0 then
                    commitPendingInner(open_entry)
                    outer_frame = nil
                elseif open_entry.outer_frame then
                    local pending = open_entry.outer_frame.pending
                    if not pending then
                        pending = {}
                        open_entry.outer_frame.pending = pending
                    end
                    pending[#pending + 1] = { open_entry.idx, t }
                end
            end
        elseif kind == "bdquo" then
            bdquo_depth = bdquo_depth + 1
        elseif kind == "ldquo" then
            if bdquo_depth > 0 then
                bdquo_depth = bdquo_depth - 1
            else
                pushOpenQuote(t)
            end
        elseif kind == "rdquo" then
            if #stack > 0 then
                closeTopQuote(t)
            end
        elseif kind == "straight" then
            local prev_ch = prevCharAcrossSegs(segs, tok.seg, tok.s)
            local next_ch = nextCharAcrossSegs(segs, tok.seg, tok.e + 1)
            local can_open = isOpeningPrevChar(prev_ch) and not isNonOpeningNextChar(next_ch)
            if can_open then
                pushOpenQuote(t)
            elseif #stack > 0 then
                closeTopQuote(t)
            end
        end
    end

    if not has_replacements then
        return
    end

    local by_seg = {}
    for t = 1, #tokens do
        local rep = replacements[t]
        if rep then
            local tok = tokens[t]
            local list = by_seg[tok.seg]
            if not list then
                list = {}
                by_seg[tok.seg] = list
            end
            list[#list + 1] = { s = tok.s, e = tok.e, rep = rep }
        end
    end

    for seg_idx, list in pairs(by_seg) do
        local src = segs[seg_idx].text
        local parts = {}
        local cursor = 1
        for i = 1, #list do
            local item = list[i]
            local before = src:sub(cursor, item.s - 1)
            if item.rep == UTF8_RAQUO or item.rep == UTF8_LDQUO then
                before = before:gsub(" +$", "")
            end
            parts[#parts + 1] = before
            parts[#parts + 1] = item.rep
            cursor = item.e + 1
            if item.rep == UTF8_LAQUO or item.rep == UTF8_BDQUO then
                while src:byte(cursor) == 0x20 do
                    cursor = cursor + 1
                end
            end
        end
        parts[#parts + 1] = src:sub(cursor)
        segs[seg_idx].text = table.concat(parts)
    end
end

local function hasWordContentStr(s)
    local i = 1
    local len = #s
    while i <= len do
        local b = s:byte(i)
        if b < 0x80 then
            if (b >= 0x30 and b <= 0x39)
                or (b >= 0x41 and b <= 0x5A)
                or (b >= 0x61 and b <= 0x7A)
            then
                return true
            end
            i = i + 1
        else
            if isUtf8LetterStart(s, i) then
                return true
            end
            if b >= 0xF0 then
                i = i + 4
            elseif b >= 0xE0 then
                i = i + 3
            elseif b >= 0xC0 then
                i = i + 2
            else
                i = i + 1
            end
        end
    end
    return false
end

local function hasWordContent(segs)
    for i = 1, #segs do
        local seg = segs[i]
        if not seg.is_tag and not seg.skip and hasWordContentStr(seg.text) then
            return true
        end
    end
    return false
end

local function consumeSpaceOrNbsp(s, pos)
    local len = #s
    local start = pos
    while pos <= len do
        if s:byte(pos) == 0x20 then
            pos = pos + 1
        elseif pos + 1 <= len and s:byte(pos) == 0xC2 and s:byte(pos + 1) == 0xA0 then
            pos = pos + 2
        else
            break
        end
    end
    return pos, pos > start
end

local function matchDashAt(s, pos)
    local b = s:byte(pos)
    if b == 0x2D then -- '-'
        if s:byte(pos + 1) == 0x2D then
            if s:byte(pos + 2) == 0x2D then
                return nil -- 3+ hyphens: leave alone
            end
            return pos + 2
        end
        return pos + 1
    elseif b == 0xE2 and s:byte(pos + 1) == 0x80 then
        local b3 = s:byte(pos + 2)
        if b3 == 0x93 or b3 == 0x94 then -- en-dash or em-dash
            return pos + 3
        end
    end
    return nil
end

local function isDialogueStartFollower(s, pos)
    if isUtf8LetterStart(s, pos) then
        return true
    end
    local b = s:byte(pos)
    if b == 0xC2 then
        return s:byte(pos + 1) == 0xAB -- <<
    elseif b == 0xE2 and s:byte(pos + 1) == 0x80 then
        local b3 = s:byte(pos + 2)
        return b3 == 0x9C or b3 == 0x9E or b3 == 0xA6 -- ldquo, bdquo, ellipsis
    end
    return false
end

local function normalizeDialogueStart(s, has_next_content)
    local dash_end = matchDashAt(s, 1)
    if not dash_end then
        return s
    end
    local after_sp, had_sp = consumeSpaceOrNbsp(s, dash_end)
    if had_sp and (after_sp <= #s or has_next_content) then
        return UTF8_MDASH .. UTF8_NBSP .. s:sub(after_sp)
    end
    if not had_sp and isDialogueStartFollower(s, dash_end) then
        return UTF8_MDASH .. UTF8_NBSP .. s:sub(dash_end)
    end
    return s
end

local function endsWithDashTriggerPunct(s, pos)
    if pos < 1 then
        return false
    end
    local b = s:byte(pos)
    if b == 0x2C or b == 0x21 or b == 0x3F then -- , ! ?
        return true
    elseif pos >= 2 and s:byte(pos - 1) == 0xC2 and b == 0xBB then -- >>
        return true
    elseif pos >= 3 and s:byte(pos - 2) == 0xE2 and s:byte(pos - 1) == 0x80 and b == 0xA6 then -- ...
        return true
    end
    return false
end

local function isAsciiDigit(b)
    return b ~= nil and b >= 0x30 and b <= 0x39
end

local function isNumericRangeHyphen(s, pos)
    if not isAsciiDigit(s:byte(pos - 1)) or not isAsciiDigit(s:byte(pos + 1)) then
        return false
    end
    local left = pos - 1
    while left > 1 and isAsciiDigit(s:byte(left - 1)) do
        left = left - 1
    end
    local right = pos + 1
    local len = #s
    while right < len and isAsciiDigit(s:byte(right + 1)) do
        right = right + 1
    end
    if left > 1 then
        if left > 2 and s:byte(left - 1) == 0x2D and isAsciiDigit(s:byte(left - 2)) then
            return false
        end
        if isLetterBefore(s, left) then
            return false
        end
    end
    if right < len then
        if right + 2 <= len and s:byte(right + 1) == 0x2D and isAsciiDigit(s:byte(right + 2)) then
            return false
        end
        if isUtf8LetterStart(s, right + 1) then
            return false
        end
    end
    return true
end

local function normalizeInlineDashes(s, has_next_content)
    local len = #s
    local i = 1
    local out = nil
    local last_emit = 1

    while i <= len do
        local p_hy = s:find("-", i, true)
        local p_u = s:find("\226\128", i, true)
        if not p_hy and not p_u then
            break
        end
        if p_hy and (not p_u or p_hy < p_u) then
            i = p_hy
        else
            i = p_u
        end
        local dash_end = matchDashAt(s, i)
        if dash_end then
            local after_sp, had_after_sp = consumeSpaceOrNbsp(s, dash_end)
            if had_after_sp and (after_sp <= len or has_next_content) then
                -- Check for preceding space/NBSP or closing punctuation (,!?...>>)
                local sp_start = i
                while sp_start > last_emit do
                    if s:byte(sp_start - 1) == 0x20 then
                        sp_start = sp_start - 1
                    elseif sp_start - 2 >= last_emit and s:byte(sp_start - 2) == 0xC2 and s:byte(sp_start - 1) == 0xA0 then
                        sp_start = sp_start - 2
                    else
                        break
                    end
                end
                local had_before_sp = sp_start < i
                local had_punct_before = not had_before_sp and endsWithDashTriggerPunct(s, i - 1)
                if had_before_sp or had_punct_before then
                    if not out then
                        out = {}
                    end
                    if sp_start > last_emit then
                        out[#out + 1] = s:sub(last_emit, sp_start - 1)
                    end
                    out[#out + 1] = UTF8_NBSP .. UTF8_MDASH .. " "
                    last_emit = after_sp
                    i = after_sp
                else
                    i = dash_end
                end
            elseif dash_end == i + 1 and i > 1 and isNumericRangeHyphen(s, i) then
                if not out then
                    out = {}
                end
                if i > last_emit then
                    out[#out + 1] = s:sub(last_emit, i - 1)
                end
                out[#out + 1] = UTF8_NDASH
                last_emit = dash_end
                i = dash_end
            else
                i = dash_end
            end
        elseif s:byte(i) == 0x2D then
            while i <= len and s:byte(i) == 0x2D do
                i = i + 1
            end
        else
            i = i + 2
        end
    end

    if not out then
        return s
    end
    if last_emit <= len then
        out[#out + 1] = s:sub(last_emit)
    end
    return table.concat(out)
end

local function cleanTextSegment(t)
    t = decodeTypoEntities(t)
    t = normalizeApostrophes(t)
    -- Convert 3+ dots before spacing cleanup so space before ellipsis ("word ...") stays intact
    if t:find("...", 1, true) then
        t = t:gsub("%.%.%.+", UTF8_ELLIPSIS)
    end
    -- Whitespace cleanup (ASCII spaces/tabs/newlines only, UTF-8 safe)
    if t:find("[\r\n\t]", 1) then
        t = t:gsub("[\r\n\t]+", " ")
    end
    if t:find("  ", 1, true) then
        t = t:gsub("  +", " ")
    end
    if t:find(" ", 1, true) then
        t = t:gsub(" +([,.;:!?%)%]])", "%1")
        t = t:gsub("([%(%[]) +", "%1")
    end
    -- Catch spaced ". . ." collapsed to "..." above so pass 1 is idempotent
    if t:find("...", 1, true) then
        t = t:gsub("%.%.%.+", UTF8_ELLIPSIS)
    end
    return t
end

local PLAIN_SEG = { text = "", is_tag = false, skip = false }
local PLAIN_SEGS = { PLAIN_SEG }

local function prettifyBlockInner(inner)
    if not inner:find("<", 1, true) then
        local t = cleanTextSegment(inner)
        if t:byte(1) == 0x20 then
            t = t:gsub("^ +", "")
        end
        if t:byte(#t) == 0x20 then
            t = t:gsub(" +$", "")
        end
        if t:find('"', 1, true) or t:find(UTF8_RDQUO, 1, true) or hasNestedGuillemetCandidate(t) then
            PLAIN_SEG.text = t
            local ok, err = pcall(prettifyQuotes, PLAIN_SEGS)
            t = PLAIN_SEG.text
            PLAIN_SEG.text = ""
            if not ok then
                error(err, 0)
            end
        end
        if hasWordContentStr(t) then
            t = normalizeDialogueStart(t, false)
            t = normalizeInlineDashes(t, false)
        end
        if t == inner then
            return inner, false
        end
        return t, true
    end

    local segs = splitBlockSegments(inner)
    local first_edit_idx, last_edit_idx
    local last_nonempty_idx = 0
    local saw_skipped_before_first = false
    local saw_skipped_after_last = false

    for i = 1, #segs do
        local seg = segs[i]
        if seg.is_cdata then
            if not first_edit_idx then
                saw_skipped_before_first = true
            else
                saw_skipped_after_last = true
            end
            last_nonempty_idx = i
        elseif not seg.is_tag then
            if seg.skip then
                if not first_edit_idx then
                    saw_skipped_before_first = true
                else
                    saw_skipped_after_last = true
                end
                if #seg.text > 0 then
                    last_nonempty_idx = i
                end
            else
                if not first_edit_idx then
                    first_edit_idx = i
                end
                last_edit_idx = i
                saw_skipped_after_last = false
                local t = cleanTextSegment(seg.text)
                seg.text = t
                if #t > 0 then
                    last_nonempty_idx = i
                end
            end
        end
    end

    if not first_edit_idx then
        return inner, false
    end

    if not saw_skipped_before_first then
        segs[first_edit_idx].text = segs[first_edit_idx].text:gsub("^ +", "")
    end
    if not saw_skipped_after_last then
        segs[last_edit_idx].text = segs[last_edit_idx].text:gsub(" +$", "")
    end

    -- Pair quotes across inline tags in this paragraph
    prettifyQuotes(segs)

    -- Dialogue-start dash and inline dashes + NBSP
    if hasWordContent(segs) then
        if not saw_skipped_before_first then
            segs[first_edit_idx].text = normalizeDialogueStart(
                segs[first_edit_idx].text,
                first_edit_idx < last_nonempty_idx
            )
        end
        for i = 1, #segs do
            local seg = segs[i]
            if not seg.is_tag and not seg.skip then
                seg.text = normalizeInlineDashes(seg.text, i < last_nonempty_idx)
            end
        end
    end

    local out = {}
    for i = 1, #segs do
        out[i] = segs[i].text
    end
    local rebuilt = table.concat(out)
    if rebuilt == inner then
        return inner, false
    end
    return rebuilt, true
end

local function prettifyBody(xml, p, body_end, out)
    local changed = 0
    local sub_changed = 0
    local title_depth = 0
    while p < body_end do
        local lt = xml:find("<", p, true)
        if not lt or lt >= body_end then
            out[#out + 1] = xml:sub(p, body_end - 1)
            break
        end
        if xml:find("^<!%-%-", lt) then
            local close_cmt = xml:find("-->", lt + 4, true)
            local next_pos = close_cmt and math.min(close_cmt + 3, body_end) or body_end
            out[#out + 1] = xml:sub(p, next_pos - 1)
            p = next_pos
        elseif xml:find("^<!%[CDATA%[", lt) then
            local close_cd = xml:find("]]>", lt + 9, true)
            local next_pos = close_cd and math.min(close_cd + 3, body_end) or body_end
            out[#out + 1] = xml:sub(p, next_pos - 1)
            p = next_pos
        elseif xml:find("^<title[>%s]", lt) then
            local gt = xml:find(">", lt + 6, true)
            if not gt or gt >= body_end then
                out[#out + 1] = xml:sub(p, body_end - 1)
                break
            end
            if xml:byte(gt - 1) ~= 0x2F then
                title_depth = title_depth + 1
            end
            out[#out + 1] = xml:sub(p, gt)
            p = gt + 1
        elseif xml:find("^</title%s*>", lt) then
            local gt = xml:find(">", lt + 7, true)
            if not gt or gt >= body_end then
                out[#out + 1] = xml:sub(p, body_end - 1)
                break
            end
            if title_depth > 0 then
                title_depth = title_depth - 1
            end
            out[#out + 1] = xml:sub(p, gt)
            p = gt + 1
        else
            local tag_name = xml:match("^<([%a][%w%-]*)[>%s]", lt)
            if tag_name and BLOCK_TEXT_TAGS[tag_name] then
                local gt = xml:find(">", lt + #tag_name + 1, true)
                if not gt or gt >= body_end then
                    out[#out + 1] = xml:sub(p, body_end - 1)
                    break
                end
                local is_self_closing = xml:byte(gt - 1) == 0x2F
                local close_tag = "</" .. tag_name .. ">"
                local close_pos = not is_self_closing and xml:find(close_tag, gt + 1, true)
                if not close_pos or close_pos >= body_end then
                    out[#out + 1] = xml:sub(p, gt)
                    p = gt + 1
                else
                    local inner = xml:sub(gt + 1, close_pos - 1)
                    if tag_name == "p" and title_depth == 0
                        and (inner:find("*", 1, true) or inner:find("&#", 1, true))
                        and isDefaultSubtitleText(extractMatchingInner(inner))
                    then
                        local attrs = xml:sub(lt + 2, gt - 1)
                        out[#out + 1] = xml:sub(p, lt - 1)
                        out[#out + 1] = "<subtitle"
                        out[#out + 1] = attrs
                        out[#out + 1] = DEFAULT_SUBTITLE_CLOSE
                        sub_changed = sub_changed + 1
                    else
                        local new_inner, did_change = prettifyBlockInner(inner)
                        if did_change then
                            out[#out + 1] = xml:sub(p, gt)
                            out[#out + 1] = new_inner
                            out[#out + 1] = close_tag
                            changed = changed + 1
                        else
                            out[#out + 1] = xml:sub(p, close_pos + #close_tag - 1)
                        end
                    end
                    p = close_pos + #close_tag
                end
            else
                out[#out + 1] = xml:sub(p, lt)
                p = lt + 1
            end
        end
    end
    return changed, sub_changed
end

local function prettifyFb2Content(xml)
    local prettified = 0
    local subtitles = 0
    local new_xml = transformBodies(xml, function(src, p, body_end, out)
        local p_cnt, s_cnt = prettifyBody(src, p, body_end, out)
        prettified = prettified + p_cnt
        subtitles = subtitles + s_cnt
        return p_cnt + s_cnt
    end)
    return new_xml, prettified + subtitles, prettified, subtitles
end

-- Shared UI feedback and rewrite runner
local function showToast(text)
    UIManager:show(InfoMessage:new{
        text = text,
        timeout = TOAST_TIMEOUT_S,
    })
end

local function applyRewrite(ui, transform_fn, empty_msg, result_msg_fn)
    loadRuntimeDeps()
    local mode = getFb2Mode(ui and ui.document)
    if not mode then
        return
    end
    local filepath = ui.document.file
    local xml, entry_path, read_err = readFb2(filepath, mode)
    if not xml then
        logger.err("fb2-prettify:", read_err, filepath)
        showToast(_("Failed to read FB2 file"))
        return
    end
    if not isUtf8Xml(xml) then
        showToast(_("Only UTF-8 FB2 files are supported"))
        return
    end

    local new_xml, count, extra1, extra2 = transform_fn(xml)
    xml = nil
    if count == 0 then
        showToast(empty_msg)
        return
    end

    local write_ok, write_err = false, nil
    local function afterClose()
        write_ok, write_err = writeFb2Atomic(filepath, mode, new_xml, entry_path)
        new_xml = nil
        if not write_ok then
            logger.err("fb2-prettify:", write_err, filepath)
        end
    end
    local function afterOpen()
        if not write_ok then
            showToast(_("Failed to update FB2 file"))
        else
            showToast(result_msg_fn(count, extra1, extra2))
        end
    end

    ui:reloadDocument(afterClose, nil, afterOpen)
end

local function applySubtitleConversion(ui, target_text)
    applyRewrite(
        ui,
        function(xml)
            return rewriteSubtitleContent(xml, target_text)
        end,
        _("No matching <p> lines found"),
        function(count)
            if count == 1 then
                return _("Replaced 1 line with <subtitle>")
            end
            return string.format(_("Replaced %d lines with <subtitle>"), count)
        end
    )
end

local function formatPrettifyToast(_total, prettified, subtitles)
    local p_part
    if prettified > 0 then
        p_part = prettified == 1
            and _("Prettified 1 paragraph")
            or string.format(_("Prettified %d paragraphs"), prettified)
        if subtitles == 0 then
            return p_part
        end
    end
    if not p_part then
        return subtitles == 1
            and _("Converted 1 subtitle")
            or string.format(_("Converted %d subtitles"), subtitles)
    end
    local s_part = subtitles == 1
        and _("converted 1 subtitle")
        or string.format(_("converted %d subtitles"), subtitles)
    return p_part .. ", " .. s_part
end

local function applyPrettify(ui)
    applyRewrite(
        ui,
        prettifyFb2Content,
        _("FB2 typography is already clean"),
        formatPrettifyToast
    )
end

-- Highlight dialog: Convert to subtitle
local function normalizeSelection(raw)
    if type(raw) ~= "string" then
        return nil
    end
    local trimmed = raw:gsub("^[\r\n]+", ""):gsub("[\r\n]+$", "")
    if trimmed:find("[\r\n]") then
        return nil
    end
    local cleaned = trimSpaces(util.cleanupSelectedText(trimmed))
    return cleaned ~= "" and cleaned or nil
end

local function showSubtitleDialog(ui, initial_text)
    loadRuntimeDeps()
    local dlg
    dlg = InputDialog:new{
        title = _("Convert <p> line to <subtitle>"),
        input = initial_text,
        input_hint = DEFAULT_SUBTITLE_TEXT,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = _("Convert"),
                    is_enter_default = true,
                    callback = function()
                        local text = trimSpaces(dlg:getInputText() or "")
                        if text == "" then
                            return
                        end
                        UIManager:close(dlg)
                        applySubtitleConversion(ui, text)
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

local orig_ReaderHighlight_init = ReaderHighlight.init
ReaderHighlight.init = function(self)
    orig_ReaderHighlight_init(self)
    self:addToHighlightDialog(HIGHLIGHT_ITEM_ID, function(this)
        return {
            text = _("Convert to subtitle"),
            show_in_highlight_dialog_func = function()
                if not getFb2Mode(this.ui and this.ui.document) then
                    return false
                end
                return normalizeSelection(this.selected_text and this.selected_text.text) ~= nil
            end,
            callback = function()
                local selected = normalizeSelection(this.selected_text and this.selected_text.text)
                local ui = this.ui
                this:onClose()
                if selected then
                    showSubtitleDialog(ui, selected)
                end
            end,
        }
    end)
end

-- Reader Tools menu: Prettify FB2
local function insertMenuId(order_list, id)
    for i = 1, #order_list do
        if order_list[i] == id then
            return
        end
    end
    for i = 1, #order_list do
        if order_list[i] == "----------------------------" or order_list[i] == "more_tools" then
            table.insert(order_list, i, id)
            return
        end
    end
    order_list[#order_list + 1] = id
end

local orig_ReaderMenu_setUpdateItemTable = ReaderMenu.setUpdateItemTable
ReaderMenu.setUpdateItemTable = function(self)
    local menu_order = require("ui/elements/reader_menu_order")
    if menu_order and menu_order.tools then
        insertMenuId(menu_order.tools, TOOLS_MENU_ID)
    end
    self.menu_items[TOOLS_MENU_ID] = {
        text = _("Prettify FB2"),
        enabled_func = function()
            return getFb2Mode(self.ui and self.ui.document) ~= nil
        end,
        callback = function()
            loadRuntimeDeps()
            local ui = self.ui
            UIManager:show(ConfirmBox:new{
                text = _("Prettify FB2 typography?\n\nThis rewrites the file in place (dashes, guillemets, ellipses, apostrophes, spacing, *** subtitles) and reloads the book."),
                ok_text = _("Prettify"),
                ok_callback = function()
                    applyPrettify(ui)
                end,
            })
        end,
    }
    return orig_ReaderMenu_setUpdateItemTable(self)
end
