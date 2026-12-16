local Device = require("device")
if not Device:isPocketBook() or not Device:hasFrontlight() then
    return
end

local inkview = require("ffi/inkview")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local powerd = Device:getPowerDevice()

local POLL_INTERVAL_SEC = 2.0

local last_on
local pollFrontlight

local function syncCachedState()
    last_on = powerd:isFrontlightOn()
    powerd.is_fl_on = last_on
end

local function isActiveAndUnlocked()
    return inkview.IsTaskActive() ~= 0 and inkview.hw_get_keylock() == 0
end

local function stopPolling()
    UIManager:unschedule(pollFrontlight)
end

local orig_stateChanged = powerd.stateChanged

pollFrontlight = function()
    if isActiveAndUnlocked() then
        local is_on = powerd:isFrontlightOn()
        if is_on ~= last_on then
            last_on = is_on
            powerd.is_fl_on = is_on
            logger.dbg("PB Frontlight Sync Patch: state changed -> on:", is_on)
            orig_stateChanged(powerd)
        end
    end
    UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
end

-- Keep last_on in sync when KOReader toggles the frontlight itself.
function powerd:stateChanged(...)
    syncCachedState()
    return orig_stateChanged(self, ...)
end

local orig_beforeSuspend = powerd.beforeSuspend
function powerd:beforeSuspend(...)
    stopPolling()
    return orig_beforeSuspend(self, ...)
end

local orig_afterResume = powerd.afterResume
function powerd:afterResume(...)
    stopPolling()
    -- Sync before Resume is broadcast so listeners (footer/header) see up-to-date frontlight state.
    syncCachedState()
    local res = orig_afterResume(self, ...)
    UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
    return res
end

syncCachedState()
UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
