local ReaderFont = require("apps/reader/modules/readerfont")
local onSetFontSize_orig = ReaderFont.onSetFontSize

ReaderFont.onSetFontSize = function(self, size)
    local res = onSetFontSize_orig(self, size)
    G_reader_settings:saveSetting("copt_font_size", self.configurable.font_size)
    return res
end
