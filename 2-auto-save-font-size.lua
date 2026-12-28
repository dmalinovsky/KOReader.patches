local ReaderFont = require("apps/reader/modules/readerfont")

local onReadSettings_orig = ReaderFont.onReadSettings
function ReaderFont:onReadSettings(config)
    local font_size = G_reader_settings:readSetting("copt_font_size")
    if font_size ~= nil then
        self.configurable.font_size = font_size
    end
    return onReadSettings_orig(self, config)
end

local onSetFontSize_orig = ReaderFont.onSetFontSize
function ReaderFont:onSetFontSize(size)
    local res = onSetFontSize_orig(self, size)
    G_reader_settings:saveSetting("copt_font_size", self.configurable.font_size)
    return res
end
