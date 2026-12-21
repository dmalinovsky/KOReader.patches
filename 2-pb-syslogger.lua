-- Persist kernel and PocketBook userspace logs (dmesg) plus compact health
-- summaries to syslogs/current.log, rotating per boot so logs survive restarts.
local Device = require("device")
if not Device:isPocketBook() then
    return
end

local UIManager = require("ui/uimanager")
local time = require("ui/time")
local powerd = Device:getPowerDevice()

local FLUSH_INTERVAL = time.s(60)
local MAX_BOOT_LOG_BYTES = 512 * 1024
local TRIM_KEEP_BYTES = 384 * 1024
local KEEP_PREV_BOOTS = 5
local ANCHOR_BYTES = 256
local SYSLOG_ACTION_READ_ALL = 3
local SYSLOG_ACTION_SIZE_BUFFER = 10
local MIN_KLOG_BUF = 65536
local MAX_KLOG_BUF = 1024 * 1024

local BOOT_ID_PATH = "/proc/sys/kernel/random/boot_id"
local UPTIME_PATH = "/proc/uptime"
local MEMINFO_PATH = "/proc/meminfo"
local SELF_STATUS_PATH = "/proc/self/status"
local BATTERY_UV_PATH = "/sys/class/power_supply/battery/voltage_now"

local DataStorage
local ffi
local ffiutil
local lfs
local logger

local initialized = false
local suspended = false
local stopped = false
local flush_pending = false
local flush_wrapper = nil
local last_flush_boottime = 0

local log_dir = nil
local current_path = nil
local boot_id = nil
local last_anchor = nil
local klog_buf = nil
local klog_buf_size = 0
local klog_warned = false

local function readFirstLine(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local line = f:read("*l")
    f:close()
    if not line then
        return nil
    end
    return (line:gsub("\r$", ""))
end

local function readBootId()
    local id = readFirstLine(BOOT_ID_PATH)
    if id and id ~= "" then
        return id
    end
    return "unknown"
end

local function readMemSummary()
    local mem_avail, mem_free
    local f = io.open(MEMINFO_PATH, "rb")
    if f then
        for line in f:lines() do
            local k, v = line:match("^(MemAvailable):%s*(%d+)")
            if k then
                mem_avail = tonumber(v)
            else
                k, v = line:match("^(MemFree):%s*(%d+)")
                if k then
                    mem_free = tonumber(v)
                end
            end
            if mem_avail and mem_free then
                break
            end
        end
        f:close()
    end

    local rss
    local sf = io.open(SELF_STATUS_PATH, "rb")
    if sf then
        for line in sf:lines() do
            local v = line:match("^VmRSS:%s*(%d+)")
            if v then
                rss = tonumber(v)
                break
            end
        end
        sf:close()
    end

    return mem_avail, mem_free, rss
end

local function formatMB(kb)
    if not kb then
        return "?"
    end
    return tostring(math.floor(kb / 1024 + 0.5)) .. "MB"
end

local function readHealthLine(tag)
    local ts = os.date("%Y-%m-%d %H:%M:%S")
    local up_line = readFirstLine(UPTIME_PATH)
    local up_num = up_line and tonumber(up_line:match("^(%d+%.?%d*)"))
    local up_str = up_num and (tostring(math.floor(up_num)) .. "s") or "?"

    local mem_avail, mem_free, rss = readMemSummary()
    local bat = powerd and powerd:getCapacity()
    local bat_str = bat and (tostring(bat) .. "%") or "?"

    local line = string.format(
        "# [%s] [%s] up=%s mem_avail=%s mem_free=%s rss=%s bat=%s",
        ts, tag, up_str, formatMB(mem_avail), formatMB(mem_free), formatMB(rss), bat_str
    )
    if powerd and powerd:isCharging() then
        line = line .. " chg=1"
    end
    local uv_line = readFirstLine(BATTERY_UV_PATH)
    local uv = uv_line and tonumber(uv_line)
    if uv then
        line = line .. " mv=" .. tostring(math.floor(uv / 1000))
    end
    return line
end

local function readKernelLog()
    if not klog_buf then
        local sz = tonumber(ffi.C.klogctl(SYSLOG_ACTION_SIZE_BUFFER, nil, 0))
        if not sz or sz <= 0 then
            sz = 262144
        end
        klog_buf_size = math.max(MIN_KLOG_BUF, math.min(MAX_KLOG_BUF, sz))
        klog_buf = ffi.new("char[?]", klog_buf_size)
    end
    local n = tonumber(ffi.C.klogctl(SYSLOG_ACTION_READ_ALL, klog_buf, klog_buf_size))
    if not n or n <= 0 then
        if not klog_warned then
            klog_warned = true
            logger.warn("pb-syslogger: klogctl read failed, errno:", ffi.errno())
        end
        return nil
    end
    return ffi.string(klog_buf, n)
end

local function extractDelta(raw)
    if not raw or #raw == 0 then
        return ""
    end
    local trimmed = raw:gsub("\n+$", "")
    local delta
    if last_anchor then
        local pos = 1
        local last_end = nil
        while true do
            local s, e = raw:find(last_anchor, pos, true)
            if not s then
                break
            end
            last_end = e
            pos = s + 1
        end
        if last_end then
            local next_pos = last_end + 1
            if raw:byte(next_pos) == 10 then
                next_pos = next_pos + 1
            end
            delta = raw:sub(next_pos)
        else
            delta = "# [RING_WRAPPED]\n" .. raw
        end
    else
        delta = raw
    end
    if #trimmed > 0 then
        last_anchor = trimmed:sub(-math.min(#trimmed, ANCHOR_BYTES))
    end
    return delta
end

local function pruneArchives()
    local archives = {}
    for name in lfs.dir(log_dir) do
        if name:match("^boot%-.*%.log$") then
            table.insert(archives, name)
        end
    end
    table.sort(archives)
    local remove_count = #archives - KEEP_PREV_BOOTS
    for i = 1, remove_count do
        os.remove(log_dir .. "/" .. archives[i])
    end
end

local function readTail(f, max_bytes)
    local sz = f:seek("end") or 0
    if sz > max_bytes then
        f:seek("set", sz - max_bytes)
    else
        f:seek("set", 0)
    end
    return f:read("*a") or ""
end

local function rotateIfNewBoot()
    local f = io.open(current_path, "rb")
    if not f then
        return false
    end
    local first_line = f:read("*l") or ""
    local old_boot_id = first_line:match("^# boot_id=([^\r\n]+)")
    if old_boot_id == boot_id then
        local tail = readTail(f, 2048)
        f:close()
        local last_data_line = nil
        for line in tail:gmatch("[^\n]+") do
            local clean = line:gsub("\r$", "")
            if clean ~= "" and clean:byte(1) ~= 35 then
                last_data_line = clean
            end
        end
        if last_data_line then
            last_anchor = last_data_line:sub(-math.min(#last_data_line, ANCHOR_BYTES))
        end
        return false
    end

    local tail = readTail(f, 1024)
    f:close()

    local last_ts, last_tag
    for line in tail:gmatch("[^\n]+") do
        local y, mo, d, h, mi, s, tag = line:match("^# %[(%d%d%d%d)%-(%d%d)%-(%d%d) (%d%d):(%d%d):(%d%d)%] %[([A-Z_]+)%]")
        if y then
            last_ts = y .. mo .. d .. "-" .. h .. mi .. s
            last_tag = tag
        end
    end
    if not last_ts then
        last_ts = os.date("%Y%m%d-%H%M%S")
    end
    local suffix = (last_tag == "EXIT") and "" or "-unclean"
    local dest = log_dir .. "/boot-" .. last_ts .. suffix .. ".log"
    os.remove(dest)
    os.rename(current_path, dest)
    pruneArchives()
    ffiutil.fsyncDirectory(log_dir)
    last_anchor = nil
    return true
end

local function trimLogIfNeeded(size)
    if not size or size <= MAX_BOOT_LOG_BYTES then
        return
    end
    local f = io.open(current_path, "rb")
    if not f then
        return
    end
    local tail = readTail(f, TRIM_KEEP_BYTES)
    f:close()
    local nl = tail:find("\n", 1, true)
    if nl then
        tail = tail:sub(nl + 1)
    end
    local tmp_path = current_path .. ".tmp"
    local tmp = io.open(tmp_path, "wb")
    if not tmp then
        return
    end
    tmp:write("# boot_id=", boot_id, "\n# [", os.date("%Y-%m-%d %H:%M:%S"), "] [TRIMMED]\n")
    tmp:write(tail)
    tmp:flush()
    ffiutil.fsyncOpenedFile(tmp)
    tmp:close()
    os.rename(tmp_path, current_path)
    ffiutil.fsyncDirectory(log_dir)
end

local function ensureInit()
    DataStorage = require("datastorage")
    ffi = require("ffi")
    ffiutil = require("ffi/util")
    lfs = require("libs/libkoreader-lfs")
    logger = require("logger")
    pcall(ffi.cdef, "int klogctl(int type, char *bufp, int len);")

    log_dir = DataStorage:getDataDir() .. "/syslogs"
    current_path = log_dir .. "/current.log"
    lfs.mkdir(log_dir)
    boot_id = readBootId()
    rotateIfNewBoot()
    initialized = true
end

local function flushLog(tag)
    if not initialized then
        ensureInit()
    end
    local created = false
    local existing = io.open(current_path, "rb")
    if existing then
        existing:close()
    else
        created = true
    end

    local raw = readKernelLog()
    local delta = raw and extractDelta(raw) or ""
    local f = io.open(current_path, "ab")
    if not f then
        return
    end
    if created then
        f:write("# boot_id=", boot_id, "\n")
    end
    f:write(readHealthLine(tag), "\n")
    if #delta > 0 then
        f:write(delta)
        if delta:byte(#delta) ~= 10 then
            f:write("\n")
        end
    end
    local size = f:seek("cur")
    f:flush()
    ffiutil.fsyncOpenedFile(f)
    f:close()
    if created then
        ffiutil.fsyncDirectory(log_dir)
    end
    trimLogIfNeeded(size)
    last_flush_boottime = time.boottime_or_realtime()
end

local function onDeferredFlush()
    flush_pending = false
    flush_wrapper = nil
    if not suspended and not stopped then
        flushLog("TICK")
    end
end

local function onStart()
    if not suspended and not stopped then
        flushLog("START")
    end
end

local function cancelPending()
    UIManager:unschedule(onStart)
    if flush_wrapper then
        UIManager:unschedule(flush_wrapper)
        flush_wrapper = nil
    end
    UIManager:unschedule(onDeferredFlush)
    flush_pending = false
end

local input = Device.input
local orig_waitEvent = input.waitEvent
function input:waitEvent(now, deadline)
    local events = orig_waitEvent(self, now, deadline)
    if initialized and not suspended and not stopped and not flush_pending then
        if (time.boottime_or_realtime() - last_flush_boottime) >= FLUSH_INTERVAL then
            flush_pending = true
            flush_wrapper = UIManager:tickAfterNext(onDeferredFlush)
        end
    end
    return events
end

local orig_beforeSuspend = powerd.beforeSuspend
function powerd:beforeSuspend(...)
    suspended = true
    cancelPending()
    if not stopped then
        flushLog("SUSPEND")
    end
    return orig_beforeSuspend(self, ...)
end

local orig_afterResume = powerd.afterResume
function powerd:afterResume(...)
    suspended = false
    local res = orig_afterResume(self, ...)
    if not stopped then
        flushLog("RESUME")
    end
    return res
end

local orig_quit = UIManager.quit
function UIManager:quit(...)
    if not stopped then
        stopped = true
        cancelPending()
        flushLog("EXIT")
        klog_buf = nil
        klog_buf_size = 0
    end
    return orig_quit(self, ...)
end

UIManager:nextTick(onStart)
