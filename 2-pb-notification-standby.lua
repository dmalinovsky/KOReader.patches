-- Hold PocketBook hardware auto-standby when a scheduled task is due within 5s
-- (mirrors upstream PR koreader/koreader#16604). Auto-skips once upstream includes it.
local Device = require("device")
if not Device:isPocketBook() then
    return
end

local UIManager = require("ui/uimanager")
if UIManager._hw_standby_allowed ~= nil then
    return
end

local time = require("ui/time")
local STANDBY_TASK_WINDOW = time.s(5)

local hw_standby_allowed = true
local orig_standbyTransition = UIManager._standbyTransition

function UIManager:_standbyTransition(...)
    local prev_count = self._prev_prevent_standby_count or 0
    local count = self._prevent_standby_count or 0
    orig_standbyTransition(self, ...)
    if count == 0 and prev_count > 0 then
        hw_standby_allowed = true
    elseif count > 0 and prev_count == 0 then
        hw_standby_allowed = false
    end
    local next_t = self:getNextTaskTime()
    local task_due_soon = next_t ~= nil and next_t <= STANDBY_TASK_WINDOW
    local hw_allowed = count == 0 and not task_due_soon
    if hw_allowed ~= hw_standby_allowed then
        Device:setAutoStandby(hw_allowed)
        hw_standby_allowed = hw_allowed
    end
end
