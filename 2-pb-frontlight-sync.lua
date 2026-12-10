local Device = require("device")
if not Device:isPocketBook() or not Device:hasFrontlight() then
    return
end

local inkview = require("ffi/inkview")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local powerd = Device:getPowerDevice()

local POLL_INTERVAL_SEC = 2.0
local RESUME_DELAY_SEC = 1.0

local last_on = powerd:isFrontlightOn()
powerd.is_fl_on = last_on

local pollFrontlight
local syncAfterResume

local function isActiveAndUnlocked()
    return inkview.IsTaskActive() ~= 0 and inkview.hw_get_keylock() == 0
end

local function stopPolling()
    UIManager:unschedule(pollFrontlight)
    UIManager:unschedule(syncAfterResume)
end

pollFrontlight = function()
    if isActiveAndUnlocked() then
        local is_on = powerd:isFrontlightOn()
        if is_on ~= last_on then
            last_on = is_on
            powerd.is_fl_on = is_on
            logger.dbg("PB Frontlight Sync Patch: state changed -> on:", is_on)
            powerd:stateChanged()
        end
    end
    UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
end

-- Silently resync after wake so the status bar update does not trigger a duplicate broadcast.
syncAfterResume = function()
    local is_on = powerd:isFrontlightOn()
    last_on = is_on
    powerd.is_fl_on = is_on
    logger.dbg("PB Frontlight Sync Patch: resumed -> on:", is_on)
    UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
end

-- Keep last_on in sync when KOReader toggles the frontlight itself.
local orig_stateChanged = powerd.stateChanged
function powerd:stateChanged(...)
    last_on = self:isFrontlightOn()
    self.is_fl_on = last_on
    return orig_stateChanged(self, ...)
end

local orig_beforeSuspend = powerd.beforeSuspend
function powerd:beforeSuspend(...)
    stopPolling()
    return orig_beforeSuspend(self, ...)
end

local orig_afterResume = powerd.afterResume
function powerd:afterResume(...)
    local res = orig_afterResume(self, ...)
    stopPolling()
    UIManager:scheduleIn(RESUME_DELAY_SEC, syncAfterResume)
    return res
end

UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
