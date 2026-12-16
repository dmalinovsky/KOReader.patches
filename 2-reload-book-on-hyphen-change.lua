-- See https://github.com/koreader/koreader/issues/13462 for the details.

local ReaderUserHyph = require("apps/reader/modules/readeruserhyph")
local Event = require("ui/event")

if type(ReaderUserHyph.loadUserDictionary) ~= "function" then
    return
end

-- Intentional full replacement (instead of wrapping) to avoid emitting UpdatePos twice.
ReaderUserHyph.loadUserDictionary = function(self, reload)
    local force = reload and true or false
    self:loadDictionary(self:isAvailable() and self:getDictionaryPath() or "", force)
    if self.ui then
        self.ui:handleEvent(Event:new("UpdatePos", force))
    end
end
