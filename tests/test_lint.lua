local mocks = require("tests.mocks")

local EXPECTED_PATCHES = {
    "2-auto-kerning-by-script.lua",
    "2-auto-save-font-size.lua",
    "2-disable-sticky-keys.lua",
    "2-fb2-prettify.lua",
    "2-fb2-to-epub.lua",
    "2-fm-unopened-filesize.lua",
    "2-open-url.lua",
    "2-pb-color-ratio-refresh.lua",
    "2-pb-frontlight-sync.lua",
    "2-pb-open-drm-native.lua",
    "2-pb-patch-sync.lua",
    "2-pb-send-to-pocketbook.lua",
    "2-pb-syslogger.lua",
    "2-reader-header.lua",
    "2-reload-book-on-hyphen-change.lua",
}

local REMOVED_PATCHES = {
    "2-fb2-mark-subtitle.lua",
    "2-pb-frontlight-sysfs.lua",
    "2-pb-keep-boot-page.lua",
    "2-pb-notification-standby.lua",
    "2-save-cre-cache-on-open.lua",
    "2-skip-repaints.lua",
}

local function fileExists(path)
    local f = io.open(path, "r")
    if f then
        f:close()
        return true
    end
    return false
end

local function readAll(path)
    local f = assert(io.open(path, "rb"))
    local s = f:read("*a")
    f:close()
    return s
end

local M = {}

function M.run()
    local passed = 0
    local function check(cond, msg)
        if not cond then
            error("LINT FAIL: " .. msg, 2)
        end
        passed = passed + 1
    end

    for _, name in ipairs(REMOVED_PATCHES) do
        check(not fileExists(mocks.REPO_ROOT .. "/" .. name), "deprecated patch still exists: " .. name)
    end

    for _, name in ipairs(EXPECTED_PATCHES) do
        local fullpath = mocks.REPO_ROOT .. "/" .. name
        check(fileExists(fullpath), "missing patch: " .. name)

        local chunk, err = loadfile(fullpath)
        check(chunk ~= nil, "syntax error in " .. name .. ": " .. tostring(err))
        local src = readAll(fullpath)
        check(src:find("(function(", 1, true) == nil,
            name .. " must avoid (function( so Send-to-PocketBook libmagic sees text/plain")

        -- Verify zero global variable leaks when loading patch under strict _G metatable
        mocks.reset()
        local leaked = {}
        local orig_mt = getmetatable(_G)
        setmetatable(_G, {
            __newindex = function(t, k, v)
                table.insert(leaked, tostring(k))
                rawset(t, k, v)
            end,
        })
        local ok_exec, exec_err = pcall(mocks.loadPatch, name)
        setmetatable(_G, orig_mt)

        check(ok_exec, "runtime load error in " .. name .. ": " .. tostring(exec_err))
        check(#leaked == 0, "global variable leak in " .. name .. ": " .. table.concat(leaked, ", "))
        if name == "2-pb-send-to-pocketbook.lua" then
            check(package.loaded["dispatcher"] == nil, name .. " must not eagerly require dispatcher at load time")
            check(package.loaded["ui/network/manager"] == nil, name .. " must not eagerly require ui/network/manager at load time")
            check(package.loaded["logger"] == nil, name .. " must not eagerly require logger at load time")
        elseif name == "2-pb-patch-sync.lua" then
            check(package.loaded["dispatcher"] == nil, name .. " must not eagerly require dispatcher at load time")
            check(package.loaded["ui/network/manager"] == nil, name .. " must not eagerly require ui/network/manager at load time")
            check(package.loaded["socket.http"] == nil, name .. " must not eagerly require socket.http at load time")
            check(package.loaded["ffi/sha2"] == nil, name .. " must not eagerly require ffi/sha2 at load time")
            check(package.loaded["json"] == nil, name .. " must not eagerly require json at load time")
            check(package.loaded["logger"] == nil, name .. " must not eagerly require logger at load time")
            check(package.loaded["ui/widget/confirmbox"] == nil, name .. " must not eagerly require ConfirmBox at load time")
        elseif name == "2-fb2-prettify.lua" then
            check(package.loaded["ffi/archiver"] == nil, name .. " must not eagerly require ffi/archiver at load time")
            check(package.loaded["ffi/util"] == nil, name .. " must not eagerly require ffi/util at load time")
            check(package.loaded["ui/widget/confirmbox"] == nil, name .. " must not eagerly require ConfirmBox at load time")
            check(package.loaded["ui/widget/infomessage"] == nil, name .. " must not eagerly require InfoMessage at load time")
            check(package.loaded["ui/widget/inputdialog"] == nil, name .. " must not eagerly require InputDialog at load time")
            check(package.loaded["logger"] == nil, name .. " must not eagerly require logger at load time")
        elseif name == "2-fm-unopened-filesize.lua" then
            check(package.loaded["listmenu"] == nil, name .. " must not eagerly require listmenu at load time")
            check(package.loaded["bookinfomanager"] == nil, name .. " must not eagerly require bookinfomanager at load time")
        end
    end

    local sync_src = readAll(mocks.REPO_ROOT .. "/2-pb-frontlight-sync.lua")
    check(sync_src:match("POLL_INTERVAL_SEC%s*=%s*2%.0") ~= nil, "2-pb-frontlight-sync.lua must preserve POLL_INTERVAL_SEC = 2.0")
    check(sync_src:match("scheduleIn%(%s*POLL_INTERVAL_SEC") == nil,
        "2-pb-frontlight-sync.lua must not schedule a permanent POLL_INTERVAL_SEC timer")

    local open_drm_src = readAll(mocks.REPO_ROOT .. "/2-pb-open-drm-native.lua")
    check(open_drm_src:match("ffi%.load") == nil, "2-pb-open-drm-native.lua must use require('ffi/inkview'), not ffi.load")

    for _, wifi_patch in ipairs({ "2-pb-send-to-pocketbook.lua", "2-pb-patch-sync.lua" }) do
        local src = readAll(mocks.REPO_ROOT .. "/" .. wifi_patch)
        check(src:match('" net on </dev/null >/dev/null 2>&1 &"') ~= nil,
            wifi_patch .. " must start netagent net on detached in background")
        check(src:find("NetDisconnect", 1, true) == nil,
            wifi_patch .. " must not call NetDisconnect")
        check(src:match('" net off >/dev/null 2>&1"') ~= nil,
            wifi_patch .. " must call synchronous netagent net off")
        check(src:find('" wifi off', 1, true) == nil,
            wifi_patch .. " must not call netagent wifi off")
        check(src:match("ffi%.load") == nil, wifi_patch .. " must use require('ffi/inkview'), not ffi.load")
    end

    local syslogger_src = readAll(mocks.REPO_ROOT .. "/2-pb-syslogger.lua")
    check(syslogger_src:match("scheduleIn") == nil,
        "2-pb-syslogger.lua must use waitEvent + CLOCK_BOOTTIME + tickAfterNext instead of scheduleIn")
    check(syslogger_src:match("os%.execute") == nil,
        "2-pb-syslogger.lua must not call os.execute")
    check(syslogger_src:match("ffi%.load") == nil,
        "2-pb-syslogger.lua must not call ffi.load")

    print(string.format("[PASS] test_lint: %d checks passed across %d patches", passed, #EXPECTED_PATCHES))
end

return M
