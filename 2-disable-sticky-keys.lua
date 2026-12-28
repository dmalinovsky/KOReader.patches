local Device = require("device")
local time = require("ui/time")
local ffi = require("ffi")
local C = ffi.C
local logger = require("logger")

local _ = require("ffi/linux_input_h")

local EV_KEY = C.EV_KEY
local KEY_RELEASE = 0
local KEY_PRESS = 1
local KEY_REPEAT = 2
local STICKY_THRESHOLD = time.ms(500)

local last_key_code = nil
local last_key_time = nil
local suppressed_codes = {}

local function filterStickyKeys(this, ev)
    if ev.type ~= EV_KEY then
        return
    end
    local code = ev.code
    local keycode = this.event_map and this.event_map[code]
    if not keycode
            or (this.event_map_adapter and this.event_map_adapter[keycode])
            or (this.fake_event_set and this.fake_event_set[keycode])
            or keycode == "Power" then
        return
    end

    local val = ev.value
    if val == KEY_PRESS then
        local now = time.now()
        if last_key_code == code and (now - last_key_time) <= STICKY_THRESHOLD then
            logger.dbg("Skipping sticky key", code)
            suppressed_codes[code] = true
            ev.value = -1 -- Set to an invalid value that will be ignored
        else
            suppressed_codes[code] = nil
            last_key_code = code
            last_key_time = now
        end
    elseif suppressed_codes[code] then
        if val == KEY_REPEAT then
            ev.value = -1
        elseif val == KEY_RELEASE then
            ev.value = -1
            suppressed_codes[code] = nil
        end
    end
end

Device.input:registerEventAdjustHook(filterStickyKeys)
