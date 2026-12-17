local Device = require("device")
if not Device:isPocketBook() or not Device:hasFrontlight() then
    return
end

local inkview = require("ffi/inkview")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local logger = require("logger")

local powerd = Device:getPowerDevice()

local POLL_INTERVAL_SEC = 2.0
local WAKE_POLL_INTERVAL_SEC = 0.5
local WAKE_BURST_CHECKS = 4
local SUSPEND_GAP = time.ms(200)

local last_on
local pollFrontlight
local burst_remaining = 0
local standby_held = false
local suspended = false

local function syncCachedState()
    last_on = powerd:isFrontlightOn()
    powerd.is_fl_on = last_on
end

local function isActiveAndUnlocked()
    return inkview.IsTaskActive() ~= 0 and inkview.hw_get_keylock() == 0
end

local function releaseStandby()
    if standby_held then
        standby_held = false
        UIManager:allowStandby()
    end
end

local function stopPolling()
    burst_remaining = 0
    releaseStandby()
    UIManager:unschedule(pollFrontlight)
end

local orig_stateChanged = powerd.stateChanged

local function checkFrontlight()
    if not isActiveAndUnlocked() then
        return false
    end
    local is_on = powerd:isFrontlightOn()
    if is_on ~= last_on then
        last_on = is_on
        powerd.is_fl_on = is_on
        logger.dbg("PB Frontlight Sync Patch: state changed -> on:", is_on)
        orig_stateChanged(powerd)
        return true
    end
    return false
end

pollFrontlight = function()
    local changed = checkFrontlight()
    if burst_remaining > 0 then
        burst_remaining = changed and 0 or (burst_remaining - 1)
        if burst_remaining > 0 then
            UIManager:scheduleIn(WAKE_POLL_INTERVAL_SEC, pollFrontlight)
            return
        end
        releaseStandby()
    end
    UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
end

-- Keep last_on in sync when KOReader toggles the frontlight itself.
function powerd:stateChanged(...)
    syncCachedState()
    if burst_remaining > 0 then
        stopPolling()
        UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
    end
    return orig_stateChanged(self, ...)
end

local orig_beforeSuspend = powerd.beforeSuspend
function powerd:beforeSuspend(...)
    suspended = true
    stopPolling()
    return orig_beforeSuspend(self, ...)
end

local orig_afterResume = powerd.afterResume
function powerd:afterResume(...)
    suspended = false
    stopPolling()
    -- Sync before Resume is broadcast so listeners (footer/header) see up-to-date frontlight state.
    syncCachedState()
    local res = orig_afterResume(self, ...)
    UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
    return res
end

local input = Device.input
local orig_waitEvent = input.waitEvent
function input:waitEvent(now, deadline)
    local boot_before = time.boottime_or_realtime()
    local mono_before = time.now()
    local events = orig_waitEvent(self, now, deadline)
    if not suspended and (not events or not events[1]) then
        local slept = (time.boottime_or_realtime() - boot_before) - (time.now() - mono_before)
        if slept >= SUSPEND_GAP and isActiveAndUnlocked() then
            if checkFrontlight() then
                stopPolling()
                UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
            else
                UIManager:unschedule(pollFrontlight)
                burst_remaining = WAKE_BURST_CHECKS
                if not standby_held then
                    standby_held = true
                    UIManager:preventStandby()
                end
                UIManager:scheduleIn(WAKE_POLL_INTERVAL_SEC, pollFrontlight)
            end
        end
    end
    return events
end

syncCachedState()
UIManager:scheduleIn(POLL_INTERVAL_SEC, pollFrontlight)
