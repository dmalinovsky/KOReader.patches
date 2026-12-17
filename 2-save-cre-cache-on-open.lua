local ReaderRolling = require("apps/reader/modules/readerrolling")
local UIManager = require("ui/uimanager")

local orig_onReaderReady = ReaderRolling.onReaderReady

local function resumeRepaints()
    UIManager:setSuspendRepaints(false)
end

local function onReloadOpened()
    UIManager:nextTick(resumeRepaints)
end

local function reloadIfOpen(ui)
    if ui.document then
        UIManager:setSuspendRepaints(true, 5)
        ui:reloadDocument(nil, true, onReloadOpened)
    end
end

local function deferReload(ui)
    UIManager:scheduleIn(0.001, reloadIfOpen, ui)
end

function ReaderRolling:onReaderReady(...)
    orig_onReaderReady(self, ...)
    local doc = self.ui.document
    if not self.ui.reloading and doc:hasCacheFile() and doc:isCacheFileStale() and not doc:isBuiltDomStale() then
        UIManager:tickAfterNext(deferReload, self.ui)
    end
end
