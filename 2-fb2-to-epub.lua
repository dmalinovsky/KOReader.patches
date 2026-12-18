local FileManager = require("apps/filemanager/filemanager")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local TOAST_TIMEOUT_S = 2

local ConfirmBox
local InfoMessage
local lfs
local fbc_bin
local fbc_cfg

local function loadRuntimeDeps()
    if lfs then
        return
    end
    local DataStorage = require("datastorage")
    ConfirmBox = require("ui/widget/confirmbox")
    InfoMessage = require("ui/widget/infomessage")
    lfs = require("libs/libkoreader-lfs")
    local data_dir = DataStorage:getDataDir()
    fbc_bin = data_dir .. "/bin/fbc"
    fbc_cfg = data_dir .. "/bin/fbc.yaml"
end

local function shellQuote(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function fb2ToEpubTarget(file)
    local lower = file:lower()
    if lower:sub(-4) == ".fb2" then
        return file:sub(1, -5) .. ".epub"
    elseif lower:sub(-8) == ".fb2.zip" then
        return file:sub(1, -9) .. ".epub"
    end
end

local function allowStandby()
    UIManager:allowStandby()
end

local function showToast(text)
    UIManager:preventStandby()
    UIManager:show(InfoMessage:new{
        text = text,
        timeout = TOAST_TIMEOUT_S,
        dismiss_callback = allowStandby,
    })
end

local function runConvert(status_msg, src_path, out_path, overwrite)
    local parts = { shellQuote(fbc_bin) }
    if lfs.attributes(fbc_cfg, "mode") == "file" then
        parts[#parts + 1] = "-c"
        parts[#parts + 1] = shellQuote(fbc_cfg)
    end
    parts[#parts + 1] = "convert --to epub3"
    if overwrite then
        parts[#parts + 1] = "--overwrite"
    end
    parts[#parts + 1] = "-o"
    parts[#parts + 1] = shellQuote(out_path)
    parts[#parts + 1] = shellQuote(src_path)
    parts[#parts + 1] = ">/dev/null 2>&1"

    local ret = os.execute(table.concat(parts, " "))
    local ok = (ret == 0 or ret == true) and lfs.attributes(out_path, "mode") == "file"

    UIManager:close(status_msg)
    if ok then
        FileManager.instance:onRefresh()
    end
    showToast(ok and _("Converted to EPUB") or _("EPUB conversion failed"))
end

local function startConvert(src_path, out_path, overwrite)
    local status_msg = InfoMessage:new{ text = _("Converting to EPUB…") }
    UIManager:show(status_msg)
    UIManager:tickAfterNext(runConvert, status_msg, src_path, out_path, overwrite)
end

local function onConvertSelected(src_path, out_path)
    loadRuntimeDeps()
    UIManager:close(FileManager.getMenuInstance().file_dialog)
    if lfs.attributes(fbc_bin, "mode") ~= "file" then
        showToast(_("fbc binary not found:\n") .. fbc_bin)
        return
    end
    if lfs.attributes(out_path, "mode") == "file" then
        UIManager:show(ConfirmBox:new{
            text = _("EPUB already exists. Overwrite it?"),
            ok_text = _("Overwrite"),
            ok_callback = function()
                startConvert(src_path, out_path, true)
            end,
        })
        return
    end
    startConvert(src_path, out_path, false)
end

local function buildDialogRow(file, is_file)
    if not is_file then
        return
    end
    local out_path = fb2ToEpubTarget(file)
    if not out_path then
        return
    end
    return {
        {
            text = _("Convert to EPUB"),
            callback = function()
                onConvertSelected(file, out_path)
            end,
        },
    }
end

FileManager:addFileDialogButtons("fb2_to_epub", buildDialogRow)
