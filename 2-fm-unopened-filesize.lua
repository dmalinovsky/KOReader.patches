-- Show file size on line 2 of CoverBrowser's detailed list view for unopened
-- books whose progress line is blank (e.g. reflowable books sorted by date).
local userpatch = require("userpatch")
local util = require("util")

local function patchCoverBrowser()
    local ListMenu = require("listmenu")
    local ListMenuItem = userpatch.getUpValue(ListMenu._updateItemsBuildUI, "ListMenuItem")
    if not ListMenuItem or ListMenuItem._unopened_filesize_patched then
        return
    end
    ListMenuItem._unopened_filesize_patched = true

    local BookInfoManager = require("bookinfomanager")
    local TextWidget, textwidget_idx = userpatch.getUpValue(ListMenuItem.update, "TextWidget")
    if not TextWidget then
        return
    end

    local pending_size
    local pending_item

    local function textWidgetNew(_, o)
        if pending_size and pending_item and pending_item.bookinfo_found and o and o.text == "" then
            o.text = pending_size
            pending_size = nil
            pending_item = nil
        end
        return TextWidget:new(o)
    end

    local TextWidget_proxy = setmetatable({ new = textWidgetNew }, { __index = TextWidget })
    userpatch.replaceUpValue(ListMenuItem.update, textwidget_idx, TextWidget_proxy)

    local orig_update = ListMenuItem.update
    local function wrappedUpdate(self, ...)
        pending_size = nil
        pending_item = nil
        local entry = self.entry
        local size = entry and (entry.is_file or entry.file) and entry.attr and entry.attr.size
        if size then
            local size_str = util.getFriendlySize(size)
            local already_shown = not BookInfoManager:getSetting("hide_file_info")
                and self.mandatory
                and self.mandatory:sub(-#size_str) == size_str
            if not already_shown then
                pending_size = size_str
                pending_item = self
            end
        end
        local ok, err = pcall(orig_update, self, ...)
        pending_size = nil
        pending_item = nil
        if not ok then
            error(err, 0)
        end
    end
    ListMenuItem.update = wrappedUpdate
end

userpatch.registerPatchPluginFunc("coverbrowser", patchCoverBrowser)
