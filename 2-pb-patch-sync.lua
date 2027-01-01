-- Sync KOReader user patches from GitHub on PocketBook devices.
local Device = require("device")
if not Device:isPocketBook() then
    return
end

local FileManagerMenu = require("apps/filemanager/filemanagermenu")
local ReaderMenu = require("apps/reader/modules/readermenu")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local REPO_CONTENTS_URL = "https://api.github.com/repos/dmalinovsky/KOReader.patches/contents?ref=main"
local NETAGENT_BIN = "/ebrmain/bin/netagent"
local MENU_ITEM_ID = "pb_patch_sync"
local NET_ON_WAIT_S = 1
local ROUTE_WAIT_STEP_S = 0.2
local ROUTE_WAIT_RETRIES = 15
local TOAST_TIMEOUT_S = 2

local ConfirmBox
local DataStorage
local InfoMessage
local NetworkMgr
local ffiutil
local http
local inkview
local json
local lfs
local logger
local sha2
local socket
local socketutil
local keepWifiAlive

local function loadRuntimeDeps()
    if NetworkMgr then
        return
    end
    ConfirmBox = require("ui/widget/confirmbox")
    DataStorage = require("datastorage")
    InfoMessage = require("ui/widget/infomessage")
    NetworkMgr = require("ui/network/manager")
    ffiutil = require("ffi/util")
    http = require("socket.http")
    inkview = require("ffi/inkview")
    json = require("json")
    lfs = require("libs/libkoreader-lfs")
    logger = require("logger")
    sha2 = require("ffi/sha2")
    socket = require("socket")
    socketutil = require("socketutil")
    keepWifiAlive = require("userpatch").getUpValue(NetworkMgr.turnOnWifi, "keepWifiAlive")
end

local function noopTurnOffWifi(_, complete_callback)
    if complete_callback then
        complete_callback()
    end
end

local function connectWifi()
    local was_connected = NetworkMgr:isConnected()
    if was_connected then
        return true, true
    end
    inkview.WiFiPower(1)
    os.execute(NETAGENT_BIN .. " net on </dev/null >/dev/null 2>&1 &")
    ffiutil.sleep(NET_ON_WAIT_S)
    if inkview.NetConnect(nil) ~= 0 then
        return false, false
    end
    if NetworkMgr:isConnected() then
        return true, false
    end
    for _ = 1, ROUTE_WAIT_RETRIES do
        ffiutil.sleep(ROUTE_WAIT_STEP_S)
        if NetworkMgr:isConnected() then
            return true, false
        end
    end
    return true, false
end

local function powerOffWifi(was_connected)
    if keepWifiAlive then
        UIManager:unschedule(keepWifiAlive)
    end
    os.execute(NETAGENT_BIN .. " net off >/dev/null 2>&1")
    inkview.WiFiPower(0)
    if was_connected then
        local orig_turn_off = NetworkMgr.turnOffWifi
        NetworkMgr.turnOffWifi = noopTurnOffWifi
        local ok, err = pcall(NetworkMgr.disableWifi, NetworkMgr, nil, true)
        NetworkMgr.turnOffWifi = orig_turn_off
        if not ok then
            error(err)
        end
    end
end

local function httpGet(url, accept_header)
    socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local sink = {}
    local req = {
        url = url,
        method = "GET",
        sink = socketutil.table_sink(sink),
    }
    if accept_header then
        req.headers = { Accept = accept_header }
    end
    local code, _, status = socket.skip(1, http.request(req))
    socketutil:reset_timeout()
    if code ~= 200 then
        return nil, tostring(status or code or "network error")
    end
    return table.concat(sink), nil
end

local function gitBlobSha1(data)
    return sha2.sha1("blob " .. #data .. "\0" .. data)
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local data = f:read("*a")
    f:close()
    return data
end

local function writeFileAtomic(path, content)
    local tmp_path = path .. ".sync.tmp"
    local f, err = io.open(tmp_path, "wb")
    if not f then
        return false, err or "Failed to create temporary file"
    end
    local ok_w, w_err = f:write(content)
    if ok_w then
        ffiutil.fsyncOpenedFile(f)
    end
    local ok_c, c_err = f:close()
    if not ok_w or not ok_c then
        os.remove(tmp_path)
        return false, w_err or c_err or "Failed to write temporary file"
    end
    local ok_mv, mv_err = os.rename(tmp_path, path)
    if not ok_mv then
        os.remove(tmp_path)
        return false, mv_err or "Failed to replace file"
    end
    ffiutil.fsyncDirectory(path)
    return true
end

local function syncPatches()
    local body, fetch_err = httpGet(REPO_CONTENTS_URL, "application/vnd.github+json")
    if not body then
        return nil, fetch_err
    end

    local ok_json, entries = pcall(json.decode, body)
    if not ok_json or type(entries) ~= "table" then
        return nil, "Invalid GitHub API response"
    end

    local remote_list = {}
    local remote_by_name = {}
    for i = 1, #entries do
        local item = entries[i]
        if type(item) == "table"
            and item.type == "file"
            and type(item.name) == "string"
            and item.name:match("^%d+%-.+%.lua$")
            and type(item.sha) == "string"
            and type(item.size) == "number"
            and type(item.download_url) == "string"
        then
            remote_list[#remote_list + 1] = item
            remote_by_name[item.name] = item
        end
    end

    if #remote_list == 0 then
        return nil, "No patches found in repository"
    end

    table.sort(remote_list, function(a, b)
        return a.name < b.name
    end)

    local patch_dir = DataStorage:getPatchesDir()
    if lfs.attributes(patch_dir, "mode") ~= "directory" then
        local ok_mk, mk_err = lfs.mkdir(patch_dir)
        if not ok_mk then
            return nil, mk_err or "Failed to create patches directory"
        end
    end

    local local_active = {}
    local local_disabled = {}
    local all_local = {}
    for entry in lfs.dir(patch_dir) do
        local fullpath = patch_dir .. "/" .. entry
        if lfs.attributes(fullpath, "mode") == "file" then
            local active_base = entry:match("^(%d+%-.+%.lua)$")
            if active_base then
                local_active[active_base] = true
                all_local[#all_local + 1] = { base = active_base, name = entry }
            else
                local dis_base = entry:match("^(%d+%-.+%.lua)%.disabled$")
                    or entry:match("^(%d+%-.+%.lua)%.old$")
                if dis_base then
                    local list = local_disabled[dis_base]
                    if not list then
                        list = {}
                        local_disabled[dis_base] = list
                    end
                    list[#list + 1] = entry
                    all_local[#all_local + 1] = { base = dis_base, name = entry }
                end
            end
        end
    end

    local installed = {}
    local updated = {}
    local failed = {}

    for i = 1, #remote_list do
        local remote = remote_list[i]
        local targets = {}
        if local_active[remote.name] then
            targets[1] = { name = remote.name, is_new = false }
        elseif local_disabled[remote.name] then
            local dis_list = local_disabled[remote.name]
            table.sort(dis_list)
            for j = 1, #dis_list do
                targets[#targets + 1] = { name = dis_list[j], is_new = false }
            end
        else
            targets[1] = { name = remote.name, is_new = true }
        end

        local downloaded_body
        local download_err
        for j = 1, #targets do
            local target = targets[j]
            local target_path = patch_dir .. "/" .. target.name
            local needs_update = target.is_new
            if not needs_update then
                local local_size = lfs.attributes(target_path, "size")
                if local_size ~= remote.size then
                    needs_update = true
                else
                    local local_data = readFile(target_path)
                    if not local_data or gitBlobSha1(local_data) ~= remote.sha then
                        needs_update = true
                    end
                end
            end

            if needs_update then
                if downloaded_body == nil and download_err == nil then
                    local dl_body, dl_err = httpGet(remote.download_url)
                    if not dl_body then
                        download_err = dl_err
                    elseif gitBlobSha1(dl_body) ~= remote.sha then
                        download_err = "SHA-1 mismatch"
                    else
                        local chunk, syntax_err = loadstring(dl_body, "@" .. remote.name)
                        if not chunk then
                            download_err = "Syntax error: " .. tostring(syntax_err)
                        else
                            downloaded_body = dl_body
                        end
                    end
                end

                if downloaded_body then
                    local ok_w, w_err = writeFileAtomic(target_path, downloaded_body)
                    if ok_w then
                        if target.is_new then
                            installed[#installed + 1] = target.name
                        else
                            updated[#updated + 1] = target.name
                        end
                    else
                        logger.err("pb-patch-sync: write failed:", target.name, w_err)
                        failed[#failed + 1] = target.name
                    end
                else
                    logger.err("pb-patch-sync: download failed:", target.name, download_err)
                    failed[#failed + 1] = target.name
                end
            end
        end
    end

    local removed = {}
    for i = 1, #all_local do
        local item = all_local[i]
        if not remote_by_name[item.base] then
            removed[#removed + 1] = item.name
        end
    end
    table.sort(removed)

    return {
        patch_dir = patch_dir,
        installed = installed,
        updated = updated,
        removed = removed,
        failed = failed,
    }
end

local function formatSummary(installed, updated, deleted, failed)
    local lines = {}
    if #installed > 0 then
        lines[#lines + 1] = _("Installed:") .. " " .. table.concat(installed, ", ")
    end
    if #updated > 0 then
        lines[#lines + 1] = _("Updated:") .. " " .. table.concat(updated, ", ")
    end
    if #deleted > 0 then
        lines[#lines + 1] = _("Deleted:") .. " " .. table.concat(deleted, ", ")
    end
    if #failed > 0 then
        lines[#lines + 1] = _("Failed:") .. " " .. table.concat(failed, ", ")
    end
    return table.concat(lines, "\n")
end

local function runSync(status_msg)
    local connected, was_connected = connectWifi()
    local result, sync_err
    if connected then
        local ok_sync, res, err = pcall(syncPatches)
        if ok_sync then
            result, sync_err = res, err
        else
            sync_err = res
        end
    end

    local ok_off, off_err = pcall(powerOffWifi, was_connected)
    UIManager:close(status_msg)
    if not ok_off then
        error(off_err, 0)
    end

    if not connected then
        UIManager:show(InfoMessage:new{
            text = _("Failed to connect to Wi-Fi"),
            timeout = TOAST_TIMEOUT_S,
        })
        return
    end

    if not result then
        logger.err("pb-patch-sync:", sync_err)
        UIManager:show(InfoMessage:new{
            text = _("Patch sync failed:") .. " " .. tostring(sync_err),
            timeout = TOAST_TIMEOUT_S,
        })
        return
    end

    local function finish(deleted)
        if #result.installed + #result.updated + #deleted > 0 then
            local summary = formatSummary(result.installed, result.updated, deleted, result.failed)
            UIManager:askForRestart(summary .. "\n\n" .. _("Restart KOReader to apply changes?"))
        elseif #result.failed > 0 then
            UIManager:show(InfoMessage:new{
                text = formatSummary(result.installed, result.updated, deleted, result.failed),
            })
        else
            UIManager:show(InfoMessage:new{
                text = #result.removed > 0 and _("No patch changes applied") or _("Patches are up to date"),
                timeout = TOAST_TIMEOUT_S,
            })
        end
    end

    if #result.removed > 0 then
        local prompt = _("Delete removed patches?") .. "\n\n" .. table.concat(result.removed, "\n")
        UIManager:show(ConfirmBox:new{
            text = prompt,
            ok_text = _("Delete"),
            cancel_text = _("Keep"),
            flush_events_on_show = true,
            ok_callback = function()
                local deleted = {}
                for i = 1, #result.removed do
                    local name = result.removed[i]
                    local ok_rm, rm_err = os.remove(result.patch_dir .. "/" .. name)
                    if ok_rm then
                        deleted[#deleted + 1] = name
                    else
                        logger.err("pb-patch-sync: delete failed:", name, rm_err)
                        result.failed[#result.failed + 1] = name
                    end
                end
                if #deleted > 0 then
                    ffiutil.fsyncDirectory(result.patch_dir)
                end
                finish(deleted)
            end,
            cancel_callback = function()
                finish({})
            end,
        })
    else
        finish({})
    end
end

local function syncUserPatches()
    loadRuntimeDeps()
    local status_msg = InfoMessage:new{ text = _("Syncing user patches...") }
    UIManager:show(status_msg)
    UIManager:tickAfterNext(runSync, status_msg)
end

local function registerDispatcherAction()
    local Dispatcher = require("dispatcher")
    Dispatcher:registerAction(MENU_ITEM_ID, {
        category = "none",
        event = "PBPatchSync",
        title = _("Sync user patches"),
        general = true,
    })
end

local function insertToolsItem(tools)
    local sep_idx
    for i, item in ipairs(tools) do
        if item == MENU_ITEM_ID then
            return
        elseif not sep_idx and item == "----------------------------" then
            sep_idx = i
        end
    end
    if sep_idx then
        table.insert(tools, sep_idx, MENU_ITEM_ID)
    else
        table.insert(tools, MENU_ITEM_ID)
    end
end

local function hookMenu(MenuClass, order_module)
    local orig_init = MenuClass.init
    function MenuClass:init(...)
        orig_init(self, ...)
        registerDispatcherAction()
    end

    local orig_setUpdateItemTable = MenuClass.setUpdateItemTable
    function MenuClass:setUpdateItemTable(...)
        insertToolsItem(require(order_module).tools)
        self.menu_items[MENU_ITEM_ID] = {
            text = _("Sync user patches"),
            callback = syncUserPatches,
        }
        return orig_setUpdateItemTable(self, ...)
    end

    local orig_onDispatcherRegisterActions = MenuClass.onDispatcherRegisterActions
    function MenuClass:onDispatcherRegisterActions(...)
        if orig_onDispatcherRegisterActions then
            orig_onDispatcherRegisterActions(self, ...)
        end
        registerDispatcherAction()
    end

    function MenuClass:onPBPatchSync()
        syncUserPatches()
        return true
    end
end

hookMenu(FileManagerMenu, "ui/elements/filemanager_menu_order")
hookMenu(ReaderMenu, "ui/elements/reader_menu_order")
