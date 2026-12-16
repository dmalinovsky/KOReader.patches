local ReaderFont = require("apps/reader/modules/readerfont")
local onSetFontSize_orig = ReaderFont.onSetFontSize

ReaderFont.onSetFontSize = function(self, size)
    local res = onSetFontSize_orig(self, size)
    local font_size = self.configurable and self.configurable.font_size
    if font_size ~= nil and G_reader_settings:readSetting("copt_font_size") ~= font_size then
        G_reader_settings:saveSetting("copt_font_size", font_size)
    end
    return res
end
