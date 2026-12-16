local Device = require("device")
local time = require("ui/time")
local ffi = require("ffi")
local C = ffi.C
local logger = require("logger")

require("ffi/linux_input_h")

local EV_KEY = C.EV_KEY
local KEY_RELEASE = 0
local KEY_PRESS = 1
local KEY_REPEAT = 2
local BTN_DIGI_MIN = 0x140 -- Ignore touch/stylus BTN_TOUCH & BTN_TOOL_* codes on generic devices
local STICKY_THRESHOLD = time.ms(500)

local last_key_code = nil
local last_key_time = nil
local suppressed_code = nil

local function filterStickyKeys(this, ev)
    if ev.type ~= EV_KEY then
        return
    end
    local code = ev.code
    if code >= BTN_DIGI_MIN then
        return
    end

    local val = ev.value
    if val == KEY_PRESS then
        local now = time.now()
        if last_key_code == code and last_key_time and (now - last_key_time) <= STICKY_THRESHOLD then
            logger.dbg("Skipping sticky key", code)
            suppressed_code = code
            ev.value = -1 -- Set to an invalid value that will be ignored
        else
            suppressed_code = nil
            last_key_code = code
            last_key_time = now
        end
    elseif suppressed_code == code then
        if val == KEY_REPEAT then
            ev.value = -1
        elseif val == KEY_RELEASE then
            ev.value = -1
            suppressed_code = nil
        end
    end
end

Device.input:registerEventAdjustHook(filterStickyKeys)
