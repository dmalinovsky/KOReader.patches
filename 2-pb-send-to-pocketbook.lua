local Device = require("device")
if not Device:isPocketBook() then
    return
end

local FileManagerMenu = require("apps/filemanager/filemanagermenu")
local ReaderMenu = require("apps/reader/modules/readermenu")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local SEND_TO_PB_BIN = "/ebrmain/bin/send_to_pb.app"
local RESOLV_CONF_PATH = "/etc/resolv.conf"
local NETAGENT_BIN = "/ebrmain/bin/netagent"
local MENU_ITEM_ID = "pb_send_to_pocketbook_sync"
local NET_ON_WAIT_S = 1
local ROUTE_WAIT_STEP_S = 0.2
local ROUTE_WAIT_RETRIES = 25
local TOAST_TIMEOUT_S = 2

local InfoMessage
local NetworkMgr
local ffiutil
local inkview
local logger
local keepWifiAlive

local function loadRuntimeDeps()
    if NetworkMgr then
        return
    end
    InfoMessage = require("ui/widget/infomessage")
    NetworkMgr = require("ui/network/manager")
    ffiutil = require("ffi/util")
    inkview = require("ffi/inkview")
    logger = require("logger")
    keepWifiAlive = require("userpatch").getUpValue(NetworkMgr.turnOnWifi, "keepWifiAlive")
end

local function refreshFileManager()
    local FileManager = package.loaded["apps/filemanager/filemanager"]
    if FileManager and FileManager.instance then
        FileManager.instance:onRefresh()
    end
end

local function noopTurnOffWifi(_, complete_callback)
    if complete_callback then
        complete_callback()
    end
end

local function hasNameserver()
    local f = io.open(RESOLV_CONF_PATH, "r")
    if not f then
        return false
    end
    for line in f:lines() do
        if line:match("^[ \t]*nameserver[ \t]+[^%s#;]+") then
            f:close()
            return true
        end
    end
    f:close()
    return false
end

local function bringUpWifi()
    inkview.WiFiPower(1)
    os.execute(NETAGENT_BIN .. " net on </dev/null >/dev/null 2>&1 &")
    ffiutil.sleep(NET_ON_WAIT_S)
    local nc_ret = inkview.NetConnect(nil)
    if nc_ret ~= 0 then
        logger.warn("pb-send-to-pocketbook: NetConnect failed, ret=", nc_ret)
        return false
    end
    if hasNameserver() and NetworkMgr:isConnected() then
        return true
    end
    for _i = 1, ROUTE_WAIT_RETRIES do
        ffiutil.sleep(ROUTE_WAIT_STEP_S)
        if hasNameserver() and NetworkMgr:isConnected() then
            return true
        end
    end
    logger.warn(
        "pb-send-to-pocketbook: route/DNS timeout, dns=", hasNameserver(),
        "wifi_on=", NetworkMgr:isWifiOn()
    )
    return false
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

local function connectAndRun(was_connected)
    local connected = was_connected or bringUpWifi()
    if not connected then
        return false, false
    end
    local ret = os.execute(SEND_TO_PB_BIN)
    local ok = (ret == 0 or ret == true)
    if not ok then
        logger.err("pb-send-to-pocketbook: sync failed, ret=", ret)
    end
    return true, ok
end

local function runSync(status_msg)
    local was_connected = NetworkMgr:isConnected()
    local call_ok, connected, ok = pcall(connectAndRun, was_connected)
    if not call_ok then
        logger.err("pb-send-to-pocketbook: unexpected error:", connected)
        connected, ok = false, false
    end

    local ok_off, off_err = pcall(powerOffWifi, was_connected)
    UIManager:close(status_msg)
    if not ok_off then
        error(off_err, 0)
    end

    if ok then
        refreshFileManager()
    end

    local text
    if not connected then
        text = _("Failed to connect to Wi-Fi")
    elseif ok then
        text = _("Send-to-PocketBook sync succeeded")
    else
        text = _("Send-to-PocketBook sync failed")
    end
    UIManager:show(InfoMessage:new{
        text = text,
        timeout = TOAST_TIMEOUT_S,
    })
end

local function syncSendToPocketBook()
    loadRuntimeDeps()
    local status_msg = InfoMessage:new{ text = _("Syncing Send-to-PocketBook…") }
    UIManager:show(status_msg)
    UIManager:tickAfterNext(runSync, status_msg)
end

local function registerDispatcherAction()
    require("dispatcher"):registerAction(MENU_ITEM_ID, {
        category = "none",
        event = "PBSendToPocketBookSync",
        title = _("Send-to-PocketBook sync"),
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
            text = _("Send-to-PocketBook sync"),
            callback = syncSendToPocketBook,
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

    function MenuClass:onPBSendToPocketBookSync()
        syncSendToPocketBook()
        return true
    end
end

hookMenu(FileManagerMenu, "ui/elements/filemanager_menu_order")
hookMenu(ReaderMenu, "ui/elements/reader_menu_order")
