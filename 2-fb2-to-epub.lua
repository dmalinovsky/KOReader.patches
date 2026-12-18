local FileManager = require("apps/filemanager/filemanager")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local TOAST_TIMEOUT_S = 2

local ConfirmBox
local InfoMessage
local lfs
local logger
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
    logger = require("logger")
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

local function runConvert(status_msg, src_path, out_path)
    local parts = { shellQuote(fbc_bin) }
    if lfs.attributes(fbc_cfg, "mode") == "file" then
        parts[#parts + 1] = "-c"
        parts[#parts + 1] = shellQuote(fbc_cfg)
    end
    -- Overwrite is already confirmed above; non-overwrite mode in fb2cng calls
    -- renameat2(RENAME_NOREPLACE) + hardlink fallback, which fails on FAT32.
    parts[#parts + 1] = "convert --to epub3 --overwrite -o"
    parts[#parts + 1] = shellQuote(out_path)
    parts[#parts + 1] = shellQuote(src_path)
    parts[#parts + 1] = ">/dev/null"

    local cmd = table.concat(parts, " ")
    local ret = os.execute(cmd)
    local out_exists = lfs.attributes(out_path, "mode") == "file"
    local ok = (ret == 0 or ret == true) and out_exists
    if not ok then
        logger.err("fb2-to-epub: conversion failed:", "ret=" .. tostring(ret), "out_exists=" .. tostring(out_exists), "cmd=" .. cmd)
    end

    UIManager:close(status_msg)
    if ok then
        FileManager.instance:onRefresh()
    end
    showToast(ok and _("Converted to EPUB") or _("EPUB conversion failed"))
end

local function startConvert(src_path, out_path)
    local status_msg = InfoMessage:new{ text = _("Converting to EPUB…") }
    UIManager:show(status_msg)
    UIManager:tickAfterNext(runConvert, status_msg, src_path, out_path)
end

local function onConvertSelected(src_path, out_path)
    loadRuntimeDeps()
    UIManager:close(FileManager.getMenuInstance().file_dialog)
    if lfs.attributes(fbc_bin, "mode") ~= "file" then
        logger.err("fb2-to-epub: fbc binary not found:", fbc_bin)
        showToast(_("fbc binary not found:\n") .. fbc_bin)
        return
    end
    if lfs.attributes(out_path, "mode") == "file" then
        UIManager:show(ConfirmBox:new{
            text = _("EPUB already exists. Overwrite it?"),
            ok_text = _("Overwrite"),
            ok_callback = function()
                startConvert(src_path, out_path)
            end,
        })
        return
    end
    startConvert(src_path, out_path)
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
