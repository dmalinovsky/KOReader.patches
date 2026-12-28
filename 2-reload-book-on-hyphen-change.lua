-- See https://github.com/koreader/koreader/issues/13462 for the details.

local ReaderUserHyph = require("apps/reader/modules/readeruserhyph")
local Event = require("ui/event")

-- Intentional full replacement (instead of wrapping) to avoid emitting UpdatePos twice.
ReaderUserHyph.loadUserDictionary = function(self, reload)
    self:loadDictionary(self:isAvailable() and self:getDictionaryPath() or "", reload and true or false)
    local doc = self.ui.document
    if doc and doc._document then
        doc._document:requestRender()
    end
    self.ui:handleEvent(Event:new("UpdatePos"))
end
