local Device = require("device")
if not Device:canOpenLink() then
    return
end

local ReaderHighlight = require("apps/reader/modules/readerhighlight")
local util = require("util")
local _ = require("gettext")

local init_orig = ReaderHighlight.init

ReaderHighlight.init = function(self)
    init_orig(self)

    self:addToHighlightDialog("08_open_url", function(this)
        return {
            text = _("Open as URL"),
            callback = function()
                local raw = this.selected_text and this.selected_text.text
                local text = ""
                if raw and raw ~= "" then
                    text = util.cleanupSelectedText(raw)
                        :gsub("\u{00AD}", "")
                        :gsub("%s+", "")
                        :gsub("[.,;:]+$", "")
                end
                this:onClose()
                if text ~= "" then
                    if not text:match("^[%a][%w+.-]*://") and not text:match("^mailto:") then
                        text = "https://" .. text
                    end
                    Device:openLink(text)
                end
            end,
        }
    end)
end
