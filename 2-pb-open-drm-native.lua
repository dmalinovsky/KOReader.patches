local Device = require("device")
if not Device:isPocketBook() then
    return
end

local FileManager = require("apps/filemanager/filemanager")
local ReaderUI = require("apps/reader/readerui")
local filemanagerutil = require("apps/filemanager/filemanagerutil")

local NATIVE_EXTS = {
    acsm = true,
    lcpl = true,
    lcpdf = true,
}

local NATIVE_READER_BIN = "/ebrmain/bin/eink-reader.app"

local OB_ADDTOLAST = 0x01
local OB_WITHRETURN = 0x02
local OPENBOOK_FLAGS = OB_ADDTOLAST + OB_WITHRETURN
local PDF_SCAN_BYTES = 65536

local Archiver
local inkview
local logger
local checked_file
local pending_fm_refresh

local function getExt(path)
    local ext = path:match("%.([^./]+)$")
    return ext and ext:lower() or nil
end

local function isDrmEpub(path)
    if not Archiver then
        Archiver = require("ffi/archiver")
    end
    local arc = Archiver.Reader:new()
    if not arc:open(path) then
        return false
    end
    local is_drm = false
    for entry in arc:iterate() do
        local entry_path = entry.path:lower()
        if entry_path == "meta-inf/rights.xml" or entry_path == "meta-inf/license.lcpl" then
            is_drm = true
            break
        end
    end
    arc:close()
    return is_drm
end

local function hasPdfDrmMarker(chunk)
    return chunk:find("/Filter%s*/EBX_HANDLER") ~= nil
        or chunk:find("/Filter%s*/Adobe%.PubSec") ~= nil
        or chunk:find("/Filter%s*/Adobe%.APS") ~= nil
end

local function isDrmPdf(path)
    local f = io.open(path, "rb")
    if not f then
        return false
    end
    local size = f:seek("end")
    if not size or size == 0 then
        f:close()
        return false
    end
    f:seek("set", 0)
    local head = f:read(math.min(size, PDF_SCAN_BYTES)) or ""
    local tail = ""
    if size > PDF_SCAN_BYTES then
        f:seek("set", size - PDF_SCAN_BYTES)
        tail = f:read(PDF_SCAN_BYTES) or ""
    end
    f:close()
    if head:find("/Encrypt", 1, true) == nil and tail:find("/Encrypt", 1, true) == nil then
        return false
    end
    return hasPdfDrmMarker(head) or hasPdfDrmMarker(tail)
end

local function shouldOpenNative(path)
    if not path then
        return false
    end
    local ext = getExt(path)
    if NATIVE_EXTS[ext] then
        return true, ext
    elseif ext == "epub" or ext == "epub3" then
        return isDrmEpub(path), ext
    elseif ext == "pdf" then
        return isDrmPdf(path), ext
    end
    return false
end

local function openInNativeReader(path, ext)
    if not inkview then
        inkview = require("ffi/inkview")
        logger = require("logger")
    end
    if FileManager.instance and (ext == "acsm" or ext == "lcpl") then
        pending_fm_refresh = true
    end
    local flags = (FileManager.instance or ReaderUI.instance) and OPENBOOK_FLAGS or OB_ADDTOLAST
    if NATIVE_EXTS[ext] then
        logger.info("pb-open-drm-native: launching via OpenBook:", path)
        inkview.OpenBook(path, nil, flags)
    else
        logger.info("pb-open-drm-native: launching via OpenBook:", NATIVE_READER_BIN, path)
        inkview.OpenBook(NATIVE_READER_BIN, path, flags)
    end
end

local orig_fm_openFile = filemanagerutil.openFile
function filemanagerutil.openFile(ui, file, caller_pre_callback, no_dialog, after_open_callback)
    local is_native, ext = shouldOpenNative(file)
    if is_native then
        if caller_pre_callback then
            caller_pre_callback()
        end
        openInNativeReader(file, ext)
        return
    end
    local prev_checked = checked_file
    checked_file = file
    local ok, err = pcall(orig_fm_openFile, ui, file, caller_pre_callback, no_dialog, after_open_callback)
    checked_file = prev_checked
    if not ok then
        error(err, 0)
    end
end

local orig_showReader = ReaderUI.showReader
function ReaderUI:showReader(file, provider, seamless, is_provider_forced, after_open_callback)
    if file and not is_provider_forced and not provider and file ~= checked_file then
        local is_native, ext = shouldOpenNative(file)
        if is_native then
            openInNativeReader(file, ext)
            return
        end
    end
    return orig_showReader(self, file, provider, seamless, is_provider_forced, after_open_callback)
end

local orig_fm_onResume = FileManager.onResume
function FileManager:onResume(...)
    local ret
    if orig_fm_onResume then
        ret = orig_fm_onResume(self, ...)
    end
    if pending_fm_refresh then
        pending_fm_refresh = false
        self:onRefresh()
    end
    return ret
end
