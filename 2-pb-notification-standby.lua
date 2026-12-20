-- Keep PocketBook awake while timed Notification and InfoMessage popups count down
-- to auto-hide, so InkView idle standby does not freeze their close timers.
local Device = require("device")
if not Device:isPocketBook() then
    return
end

local UIManager = require("ui/uimanager")
local Notification = require("ui/widget/notification")
local InfoMessage = require("ui/widget/infomessage")

local function patchTimedWidget(cls)
    local orig_onShow = cls.onShow
    local orig_onCloseWidget = cls.onCloseWidget

    local function wrappedOnShow(self, ...)
        local ret = orig_onShow(self, ...)
        if self.timeout and not self._standby_prevented then
            self._standby_prevented = true
            UIManager:preventStandby()
        end
        return ret
    end

    local function wrappedOnCloseWidget(self, ...)
        if self._standby_prevented then
            self._standby_prevented = false
            UIManager:allowStandby()
        end
        return orig_onCloseWidget(self, ...)
    end

    cls.onShow = wrappedOnShow
    cls.onCloseWidget = wrappedOnCloseWidget
end

patchTimedWidget(Notification)
patchTimedWidget(InfoMessage)
