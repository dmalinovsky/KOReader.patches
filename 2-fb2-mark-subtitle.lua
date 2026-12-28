-- Convert matching <p>...</p> separator lines (e.g. "***") inside FB2 <body>
-- sections to <subtitle>...</subtitle> for UTF-8 .fb2.zip files.
local ReaderHighlight = require("apps/reader/modules/readerhighlight")
local UIManager = require("ui/uimanager")
local util = require("util")
local _ = require("gettext")

local HIGHLIGHT_ITEM_ID = "09_fb2_mark_subtitle"
local TOAST_TIMEOUT_S = 2
local UTF8_NBSP = "\194\160"

local INLINE_FORMAT_TAGS = {
    strong = true,
    emphasis = true,
    strikethrough = true,
    style = true,
    sub = true,
    sup = true,
    code = true,
}

local Archiver
local InfoMessage
local InputDialog
local ffiutil
local logger

local function loadRuntimeDeps()
    if Archiver then
        return
    end
    Archiver = require("ffi/archiver")
    InfoMessage = require("ui/widget/infomessage")
    InputDialog = require("ui/widget/inputdialog")
    ffiutil = require("ffi/util")
    logger = require("logger")
end

local function isFb2ZipDocument(doc)
    return doc ~= nil
        and type(doc.file) == "string"
        and doc.file:lower():sub(-8) == ".fb2.zip"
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

local function rewriteFb2Content(xml, target)
    target = trimSpaces(target)
    if target == "" then
        return xml, 0
    end
    local escaped_target = xmlEscape(target)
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

            local p = body_gt + 1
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
                elseif xml:find("^<title[>%s]", lt) then
                    local close_title = xml:find("</title>", lt + 6, true)
                    local next_pos = close_title and math.min(close_title + 8, body_end) or body_end
                    out[#out + 1] = xml:sub(p, next_pos - 1)
                    p = next_pos
                elseif xml:find("^<p[>%s]", lt) then
                    local gt = xml:find(">", lt + 2, true)
                    if not gt or gt >= body_end then
                        out[#out + 1] = xml:sub(p, body_end - 1)
                        break
                    end
                    local attrs = xml:sub(lt + 2, gt - 1)
                    local close_p = attrs:sub(-1) ~= "/" and xml:find("</p>", gt + 1, true)
                    if not close_p or close_p >= body_end then
                        out[#out + 1] = xml:sub(p, gt)
                        p = gt + 1
                    else
                        if extractMatchingInner(xml:sub(gt + 1, close_p - 1)) == target then
                            out[#out + 1] = xml:sub(p, lt - 1)
                            out[#out + 1] = "<subtitle"
                            out[#out + 1] = attrs
                            out[#out + 1] = ">"
                            out[#out + 1] = escaped_target
                            out[#out + 1] = "</subtitle>"
                            total = total + 1
                        else
                            out[#out + 1] = xml:sub(p, close_p + 3)
                        end
                        p = close_p + 4
                    end
                else
                    out[#out + 1] = xml:sub(p, lt)
                    p = lt + 1
                end
            end

            out[#out + 1] = "</body>"
            pos = body_end + 7
        end
    end

    if total == 0 then
        return xml, 0
    end
    return table.concat(out), total
end

local function readFb2FromZip(filepath)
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

local function isUtf8Xml(xml)
    local head = xml:sub(1, 512)
    local enc = head:match("<%?xml[^>]*encoding%s*=%s*[\"']([^\"']+)[\"']")
    if not enc then
        return true
    end
    return enc:lower():gsub("[%s_%-]", "") == "utf8"
end

local function writeZipFileAtomic(filepath, new_content, target_entry_path)
    local tmp_path = filepath .. ".subtitle.tmp"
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

local function showToast(text)
    UIManager:show(InfoMessage:new{
        text = text,
        timeout = TOAST_TIMEOUT_S,
    })
end

local function applyConversion(ui, target_text)
    loadRuntimeDeps()
    if not ui or not isFb2ZipDocument(ui.document) then
        return
    end
    local filepath = ui.document.file
    local xml, entry_path, read_err = readFb2FromZip(filepath)
    if not xml then
        logger.err("fb2-mark-subtitle:", read_err, filepath)
        showToast(_("Failed to read FB2 file"))
        return
    end
    if not isUtf8Xml(xml) then
        showToast(_("Only UTF-8 FB2 files are supported"))
        return
    end

    local new_xml, count = rewriteFb2Content(xml, target_text)
    xml = nil
    if count == 0 then
        showToast(_("No matching <p> lines found"))
        return
    end

    local write_ok, write_err = false, nil
    local function afterClose()
        write_ok, write_err = writeZipFileAtomic(filepath, new_xml, entry_path)
        new_xml = nil
        if not write_ok then
            logger.err("fb2-mark-subtitle:", write_err, filepath)
        end
    end
    local function afterOpen()
        if not write_ok then
            showToast(_("Failed to update FB2 file"))
        elseif count == 1 then
            showToast(_("Replaced 1 line with <subtitle>"))
        else
            showToast(string.format(_("Replaced %d lines with <subtitle>"), count))
        end
    end

    ui:reloadDocument(afterClose, nil, afterOpen)
end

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
        input_hint = "***",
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
                        applyConversion(ui, text)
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
                if not isFb2ZipDocument(this.ui and this.ui.document) then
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
