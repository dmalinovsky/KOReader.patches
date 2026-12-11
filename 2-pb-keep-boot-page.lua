local Device = require("device")
if not Device:isPocketBook() then
    return
end

local ffi = require("ffi")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local ffiUtil = require("ffi/util")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ReaderUI = require("apps/reader/readerui")

local Screen = Device.screen

local BOOT_FLAG = "/tmp/koreader_pb_boot_page_done"
local WATCHDOG_TIMEOUT_SEC = 15.0

local CACHE_DIR = DataStorage:getDataDir() .. "/cache"
local RAW_PATH = CACHE_DIR .. "/pb_boot_page.raw"
local META_PATH = CACHE_DIR .. "/pb_boot_page.meta"

local function normalizePath(path)
    if type(path) ~= "string" or path == "" then
        return ""
    end
    local real = ffiUtil.realpath(path)
    return real or path
end

local function getReaderPos(reader)
    if not reader or not reader.document then
        return ""
    end
    if reader.paging and reader.paging.current_page then
        return "p:" .. tostring(reader.paging.current_page)
    end
    if reader.rolling and reader.document.getXPointer then
        local ok, xp = pcall(reader.document.getXPointer, reader.document)
        if ok and xp then
            return "x:" .. tostring(xp)
        end
    end
    if reader.view and reader.view.state and reader.view.state.page then
        return "v:" .. tostring(reader.view.state.page)
    end
    return ""
end

local function readMeta()
    local f = io.open(META_PATH, "rb")
    if not f then
        return nil
    end
    local meta = {}
    for line in f:lines() do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k then
            meta[k] = v
        end
    end
    f:close()
    if not meta.file or not meta.size then
        return nil
    end
    meta.w = tonumber(meta.w)
    meta.h = tonumber(meta.h)
    meta.stride = tonumber(meta.stride)
    meta.bb_type = tonumber(meta.bb_type)
    meta.bb_rot = tonumber(meta.bb_rot)
    meta.bb_inv = tonumber(meta.bb_inv)
    meta.rot_mode = tonumber(meta.rot_mode)
    meta.night_mode = tonumber(meta.night_mode)
    meta.size = tonumber(meta.size)
    return meta
end

local function writeFileAtomic(path, content)
    local tmp_path = path .. ".tmp"
    local f, err = io.open(tmp_path, "wb")
    if not f then
        return false, err
    end
    local ok_w, werr = f:write(content)
    if ok_w then
        f:flush()
    end
    f:close()
    if not ok_w then
        os.remove(tmp_path)
        return false, werr
    end
    local ok_r, rerr = os.rename(tmp_path, path)
    if not ok_r then
        os.remove(tmp_path)
        return false, rerr
    end
    return true
end

local function isCleanReaderOnTop(reader)
    local stack = UIManager._window_stack
    if type(stack) ~= "table" or #stack == 0 then
        return false
    end
    local found_reader = false
    for _, win in ipairs(stack) do
        local w = win and win.widget
        if w == reader then
            found_reader = true
        elseif w and not w.toast then
            return false
        end
    end
    return found_reader
end

local function saveBootSnapshot(trigger)
    local reader = ReaderUI.instance
    if not reader or not reader.document or not reader.document.file then
        logger.dbg("PB Keep Boot Page: skip save (" .. tostring(trigger) .. "), no open book")
        return
    end

    local bb = Screen and Screen.bb
    if not bb or not bb.data then
        logger.warn("PB Keep Boot Page: skip save, Screen.bb unavailable")
        return
    end

    local file = normalizePath(reader.document.file)
    local pos = getReaderPos(reader)
    local w = tonumber(bb.w)
    local h = tonumber(bb.h)
    local stride = tonumber(bb.stride)
    local bb_type = bb:getType()
    local bb_rot = bb:getRotation()
    local bb_inv = bb:getInverse()
    local rot_mode = Screen:getRotationMode()
    local night_mode = Screen.night_mode and 1 or 0
    local byte_size = stride * h

    if not byte_size or byte_size <= 0 then
        return
    end

    -- Skip rewriting if the saved snapshot already matches this exact page and mode.
    local prev = readMeta()
    if prev
        and prev.file == file
        and prev.pos == pos
        and prev.w == w
        and prev.h == h
        and prev.stride == stride
        and prev.bb_type == bb_type
        and prev.bb_rot == bb_rot
        and prev.bb_inv == bb_inv
        and prev.rot_mode == rot_mode
        and prev.night_mode == night_mode
        and prev.size == byte_size
        and lfs.attributes(RAW_PATH, "size") == byte_size
    then
        logger.dbg("PB Keep Boot Page: snapshot unchanged (" .. tostring(trigger) .. "), skipping write")
        return
    end

    if lfs.attributes(CACHE_DIR, "mode") ~= "directory" then
        lfs.mkdir(CACHE_DIR)
    end

    local src_bb = bb
    local temp_bb = nil
    if not isCleanReaderOnTop(reader) then
        local ok_new, offscreen = pcall(Blitbuffer.new, w, h, bb_type, nil, stride)
        if ok_new and offscreen and tonumber(offscreen.stride) == stride and tonumber(offscreen.h) == h then
            offscreen:setRotation(bb_rot)
            offscreen:setInverse(bb_inv)
            offscreen:fill(Blitbuffer.COLOR_WHITE)
            local ok_paint, paint_err = pcall(reader.paintTo, reader, offscreen, 0, 0)
            if ok_paint then
                src_bb = offscreen
                temp_bb = offscreen
                logger.dbg("PB Keep Boot Page: rendered clean page offscreen for snapshot")
            else
                offscreen:free()
                logger.warn("PB Keep Boot Page: offscreen paint failed, using Screen.bb:", paint_err)
            end
        elseif ok_new and offscreen then
            offscreen:free()
        end
    end

    local raw_str = ffi.string(src_bb.data, byte_size)
    if temp_bb then
        temp_bb:free()
    end

    local ok_raw, raw_err = writeFileAtomic(RAW_PATH, raw_str)
    if not ok_raw then
        logger.warn("PB Keep Boot Page: failed to write raw snapshot:", raw_err)
        return
    end

    local safe_file = file:gsub("[\r\n]", "")
    local safe_pos = pos:gsub("[\r\n]", "")
    local meta_lines = {
        "file=" .. safe_file,
        "pos=" .. safe_pos,
        "w=" .. tostring(w),
        "h=" .. tostring(h),
        "stride=" .. tostring(stride),
        "bb_type=" .. tostring(bb_type),
        "bb_rot=" .. tostring(bb_rot),
        "bb_inv=" .. tostring(bb_inv),
        "rot_mode=" .. tostring(rot_mode),
        "night_mode=" .. tostring(night_mode),
        "size=" .. tostring(byte_size),
    }
    local ok_meta, meta_err = writeFileAtomic(META_PATH, table.concat(meta_lines, "\n") .. "\n")
    if not ok_meta then
        logger.warn("PB Keep Boot Page: failed to write snapshot meta:", meta_err)
        return
    end

    logger.dbg("PB Keep Boot Page: saved snapshot (" .. tostring(trigger) .. "), bytes:", byte_size)
end

local function safeSaveBootSnapshot(trigger)
    local ok, err = pcall(saveBootSnapshot, trigger)
    if not ok then
        logger.warn("PB Keep Boot Page: save error (" .. tostring(trigger) .. "):", err)
    end
end

-- Always install suspend/exit/poweroff hooks so every session updates the boot page before shutdown.
local function installSaveHooks()
    if UIManager.event_handlers and type(UIManager.event_handlers.Suspend) == "function" then
        local orig_suspend = UIManager.event_handlers.Suspend
        local function wrappedSuspend(...)
            safeSaveBootSnapshot("Suspend")
            return orig_suspend(...)
        end
        UIManager.event_handlers.Suspend = wrappedSuspend
    end

    if UIManager.event_handlers and type(UIManager.event_handlers.Exit) == "function" then
        local orig_exit = UIManager.event_handlers.Exit
        local function wrappedExit(...)
            safeSaveBootSnapshot("EVT_EXIT")
            return orig_exit(...)
        end
        UIManager.event_handlers.Exit = wrappedExit
    end

    if type(UIManager.poweroff_action) == "function" then
        local orig_poweroff = UIManager.poweroff_action
        local function wrappedPoweroff(...)
            safeSaveBootSnapshot("poweroff")
            return orig_poweroff(...)
        end
        UIManager.poweroff_action = wrappedPoweroff
    end

    if type(UIManager.reboot_action) == "function" then
        local orig_reboot = UIManager.reboot_action
        local function wrappedReboot(...)
            safeSaveBootSnapshot("reboot")
            return orig_reboot(...)
        end
        UIManager.reboot_action = wrappedReboot
    end

    if type(UIManager.broadcastEvent) == "function" then
        local orig_broadcast = UIManager.broadcastEvent
        local function wrappedBroadcast(self, event, ...)
            if event and (event.name == "Suspend" or event.name == "Close") then
                safeSaveBootSnapshot("broadcast:" .. tostring(event.name))
            end
            return orig_broadcast(self, event, ...)
        end
        UIManager.broadcastEvent = wrappedBroadcast
    end

    if type(UIManager.quit) == "function" then
        local orig_quit = UIManager.quit
        local function wrappedQuit(self, ...)
            safeSaveBootSnapshot("quit")
            return orig_quit(self, ...)
        end
        UIManager.quit = wrappedQuit
    end

    logger.dbg("PB Keep Boot Page: save hooks installed")
end

installSaveHooks()

-- Run boot restore and refresh lock only on the very first KOReader launch after a cold boot.
if lfs.attributes(BOOT_FLAG, "mode") == "file" then
    logger.dbg("PB Keep Boot Page: skipping boot restore, not first launch after boot")
    return
end

local flag_file = io.open(BOOT_FLAG, "w")
if flag_file then
    flag_file:write("1")
    flag_file:close()
end

local blocked = true
local allow_snapshot_refresh = false
local opening_book = false
local suppressed_count = 0

local REFRESH_METHODS = {
    "refresh",
    "_refresh",
    "refreshFull",
    "refreshPartial",
    "refreshUI",
    "refreshFast",
    "refreshA2",
    "refreshFlashPartial",
    "refreshFlashUI",
    "refreshSmart",
    "refreshSlow",
    "_updateFull",
    "_updatePartial",
    "_updateFast",
}

local function isInstanceOf(obj, cls)
    local mt = getmetatable(obj)
    while mt do
        if mt == cls then
            return true
        end
        mt = getmetatable(mt)
    end
    return false
end

local function restoreBootSnapshot(target_file)
    local meta = readMeta()
    if not meta then
        logger.dbg("PB Keep Boot Page: no saved snapshot yet")
        return false
    end

    local norm_target = normalizePath(target_file)
    if meta.file ~= norm_target then
        logger.dbg("PB Keep Boot Page: snapshot book mismatch, skipping restore")
        return false
    end

    local bb = Screen and Screen.bb
    if not bb or not bb.data then
        logger.warn("PB Keep Boot Page: Screen.bb unavailable on boot")
        return false
    end

    local w = tonumber(bb.w)
    local h = tonumber(bb.h)
    local stride = tonumber(bb.stride)
    local bb_type = bb:getType()
    local bb_rot = bb:getRotation()
    local bb_inv = bb:getInverse()
    local rot_mode = Screen:getRotationMode()
    local night_mode = Screen.night_mode and 1 or 0
    local expected_size = stride * h

    if meta.w ~= w
        or meta.h ~= h
        or meta.stride ~= stride
        or meta.bb_type ~= bb_type
        or meta.bb_rot ~= bb_rot
        or meta.bb_inv ~= bb_inv
        or meta.rot_mode ~= rot_mode
        or meta.night_mode ~= night_mode
        or meta.size ~= expected_size
    then
        logger.dbg("PB Keep Boot Page: snapshot geometry/mode mismatch, skipping restore")
        return false
    end

    local f = io.open(RAW_PATH, "rb")
    if not f then
        logger.dbg("PB Keep Boot Page: raw snapshot file missing")
        return false
    end
    local raw_str = f:read("*a")
    f:close()

    if not raw_str or #raw_str ~= expected_size then
        logger.warn("PB Keep Boot Page: raw snapshot size mismatch, skipping restore")
        return false
    end

    ffi.copy(bb.data, raw_str, expected_size)

    allow_snapshot_refresh = true
    local ok_ref, ref_err = pcall(Screen.refreshUI, Screen, 0, 0, Screen:getWidth(), Screen:getHeight())
    allow_snapshot_refresh = false
    if not ok_ref then
        logger.warn("PB Keep Boot Page: refreshUI failed during restore:", ref_err)
        return false
    end

    logger.dbg("PB Keep Boot Page: restored snapshot via refreshUI, bytes:", expected_size)
    return true
end

local screen_hooks = {}
local orig_forceRePaint = UIManager.forceRePaint
local orig_show = UIManager.show
local orig_showReaderCoroutine = ReaderUI.showReaderCoroutine
local wrapped_forceRePaint
local wrapped_show
local wrapped_showReaderCoroutine
local onWatchdog

local function unblock(reason, request_repaint)
    if not blocked then
        return
    end
    blocked = false
    allow_snapshot_refresh = false
    UIManager:unschedule(onWatchdog)

    for name, hook in pairs(screen_hooks) do
        if rawget(Screen, name) == hook.wrapper then
            Screen[name] = hook.orig_own
        end
    end
    if UIManager.forceRePaint == wrapped_forceRePaint then
        UIManager.forceRePaint = orig_forceRePaint
    end
    if UIManager.show == wrapped_show then
        UIManager.show = orig_show
    end
    if ReaderUI.showReaderCoroutine == wrapped_showReaderCoroutine then
        ReaderUI.showReaderCoroutine = orig_showReaderCoroutine
    end

    logger.dbg("PB Keep Boot Page: unblocked ->", reason, "suppressed:", suppressed_count)

    if request_repaint then
        UIManager:setDirty("all", "ui")
    end
end

onWatchdog = function()
    logger.warn("PB Keep Boot Page: watchdog timeout, forcing unblock")
    unblock("watchdog timeout", true)
end

for _, name in ipairs(REFRESH_METHODS) do
    local orig_fn = Screen[name]
    if type(orig_fn) == "function" then
        local orig_own = rawget(Screen, name)
        local wrapper = function(self, ...)
            if blocked and not allow_snapshot_refresh then
                suppressed_count = suppressed_count + 1
                logger.dbg("PB Keep Boot Page: suppressed Screen:" .. name)
                return
            end
            return orig_fn(self, ...)
        end
        screen_hooks[name] = { orig_own = orig_own, wrapper = wrapper }
        Screen[name] = wrapper
    end
end

wrapped_forceRePaint = function(self, ...)
    if blocked then
        suppressed_count = suppressed_count + 1
        logger.dbg("PB Keep Boot Page: suppressed UIManager:forceRePaint")
        return
    end
    return orig_forceRePaint(self, ...)
end
UIManager.forceRePaint = wrapped_forceRePaint

wrapped_showReaderCoroutine = function(self, file, provider, seamless)
    if not blocked then
        return orig_showReaderCoroutine(self, file, provider, seamless)
    end
    opening_book = true
    -- Restore immediately so only the initial boot book open is intercepted.
    ReaderUI.showReaderCoroutine = orig_showReaderCoroutine

    -- Paint the last saved page before the ~2-3s synchronous book open starts.
    local ok_rst, rst_err = pcall(restoreBootSnapshot, file)
    if not ok_rst then
        logger.warn("PB Keep Boot Page: restore error:", rst_err)
    end

    logger.dbg("PB Keep Boot Page: opening synchronously with seamless=true")

    local function runShowReader()
        self:doShowReader(file, provider, true)
    end
    local co = coroutine.create(runShowReader)
    local ok, err = coroutine.resume(co)
    if not ok or err ~= nil then
        logger.err("PB Keep Boot Page: doShowReader failed:", debug.traceback(co, err, 1))
        unblock("doShowReader error", true)
        Device:setIgnoreInput(false)
        if Device.input and Device.input.inhibitInputUntil then
            Device.input:inhibitInputUntil(0.2)
        end
        UIManager:show(InfoMessage:new{
            text = "Error loading document",
        })
    end
end
ReaderUI.showReaderCoroutine = wrapped_showReaderCoroutine

wrapped_show = function(self, widget, ...)
    if blocked and widget then
        local wname = widget.id or widget.name or tostring(widget)
        if isInstanceOf(widget, ReaderUI) or widget.name == "ReaderUI" then
            local res = orig_show(self, widget, ...)
            unblock("ReaderUI ready", true)
            return res
        elseif opening_book and widget.toast then
            logger.dbg("PB Keep Boot Page: keeping screen locked during toast:", wname)
        else
            unblock("widget shown: " .. wname, false)
        end
    end
    return orig_show(self, widget, ...)
end
UIManager.show = wrapped_show

UIManager:scheduleIn(WATCHDOG_TIMEOUT_SEC, onWatchdog)
logger.dbg("PB Keep Boot Page: armed for first boot")
