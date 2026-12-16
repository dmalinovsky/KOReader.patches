-- Keep previous screen visible during initial book loading

local UIManager = require("ui/uimanager")
local time = require("ui/time")

local SKIP_SECONDS = 15
local deadline = time.now() + time.s(SKIP_SECONDS)

local orig = UIManager.forceRePaint
local wrapped
wrapped = function(self, ...)
    if time.now() >= deadline then
        if UIManager.forceRePaint == wrapped then
            UIManager.forceRePaint = orig
        end
        return orig(self, ...)
    end
end
UIManager.forceRePaint = wrapped
