-- User patch: Block-ratio HQ color threshold for PocketBook Color devices.
-- Place in koreader/patches/2-pb-color-ratio-refresh.lua
-- Boosts saturation for any color (even on PartialUpdate), while triggering
-- flashing PartialUpdateHQ only when colored 32x32 tiles cover >= 7.5% of the rect.

local Device = require("device")
if not Device:isPocketBook() or not Device:hasColorScreen() then
    return
end

local ffi = require("ffi")
local inkview = ffi.load("inkview")
local _posix_h = require("ffi/posix_h")
local _inkview_h = require("ffi/inkview_h")

local C = ffi.C
local min = math.min
local uint8pt_rodata = ffi.typeof("const uint8_t*")

local COLOR_BLOCK_SIZE = 32
local COLOR_HQ_MIN_RATIO = 0.075

local Screen = Device.screen
if not Screen then
    return
end

local saved_fb = nil
local saved_fb_size = 0

local function _freeSavedFB()
    if saved_fb ~= nil then
        ffi.gc(saved_fb, nil)
        C.free(saved_fb)
        saved_fb = nil
        saved_fb_size = 0
    end
end

local function _saveRawFB(fb)
    local size = tonumber(fb.fb_size) or 0
    local area_size = (tonumber(fb._finfo.line_length) or 0) * (tonumber(fb._vinfo.height) or 0)
    if size <= 0 or area_size <= 0 or size < area_size or fb.data == nil then
        return false
    end
    if saved_fb == nil or saved_fb_size ~= size then
        _freeSavedFB()
        local buf = C.malloc(size)
        if buf == nil then
            return false
        end
        saved_fb = ffi.gc(buf, C.free)
        saved_fb_size = size
    end
    ffi.copy(saved_fb, fb.data, size)
    return true
end

local function _restoreRawFB(fb)
    if saved_fb ~= nil and saved_fb_size > 0 and fb.data ~= nil then
        if tonumber(fb.fb_size) == saved_fb_size then
            ffi.copy(fb.data, saved_fb, saved_fb_size)
        end
    end
end

local function _getPhysicalRect(fb, x, y, w, h)
    local bb = fb.full_bb or fb.bb
    x, y, w, h = bb:getBoundedRect(x, y, w, h)
    return bb:getPhysicalRect(x, y, w, h)
end

local function _analyzeColorInPhysicalRect(bb, px, py, pw, ph)
    if not bb or pw <= 0 or ph <= 0 then
        return false, false
    end
    local bpp = bb:getBytesPerPixel()
    if bpp ~= 3 and bpp ~= 4 then
        return false, false
    end

    local base = ffi.cast(uint8pt_rodata, bb.data)
    local stride = tonumber(bb.stride)
    local threshold_area = (pw * ph) * COLOR_HQ_MIN_RATIO
    local color_area = 0
    local has_any_color = false

    local step_x = bpp * 2
    local step_y = stride * 2
    local x_limit = px + pw
    local y_limit = py + ph

    for by = py, y_limit - 1, COLOR_BLOCK_SIZE do
        local bh = min(COLOR_BLOCK_SIZE, y_limit - by)
        for bx = px, x_limit - 1, COLOR_BLOCK_SIZE do
            local bw = min(COLOR_BLOCK_SIZE, x_limit - bx)
            local row_start = by * stride + bx * bpp
            local row_span = (bw - 1) * bpp
            local toggle = bw > 1 and bpp or 0
            local shift = 0
            local block_has_color = false

            for _ = 1, bh, 2 do
                for idx = row_start + shift, row_start + row_span, step_x do
                    local r = base[idx]
                    if r ~= base[idx + 1] or r ~= base[idx + 2] then
                        block_has_color = true
                        break
                    end
                end
                if block_has_color then
                    break
                end
                shift = toggle - shift
                row_start = row_start + step_y
            end

            if block_has_color then
                has_any_color = true
                color_area = color_area + bw * bh
                if color_area >= threshold_area then
                    return true, true
                end
            end
        end
    end

    return has_any_color, false
end

local function _shouldUseColorRefresh(fb, px, py, pw, ph, is_full)
    local bb = fb.full_bb or fb.bb
    local has_any_color, has_hq_color = _analyzeColorInPhysicalRect(bb, px, py, pw, ph)
    local is_page_sized = is_full or (pw * ph * 2) >= (fb._vinfo.width * fb._vinfo.height)

    local use_hq = fb.panel_has_color or (is_full and has_any_color or has_hq_color)

    if is_page_sized then
        fb.panel_has_color = has_hq_color
    elseif has_hq_color then
        fb.panel_has_color = true
    end

    return use_hq, has_any_color
end

local function _adjustAreaColours(fb)
    fb.debug("adjusting image color saturation")
    inkview.adjustAreaDefault(fb.data, fb._finfo.line_length, fb._vinfo.width, fb._vinfo.height)
end

local function _updatePartial(fb, x, y, w, h, dither)
    x, y, w, h = _getPhysicalRect(fb, x, y, w, h)
    if w <= 0 or h <= 0 then
        return
    end

    fb.debug("refresh: inkview partial", x, y, w, h, dither)

    local use_hq, has_any_color = _shouldUseColorRefresh(fb, x, y, w, h, false)
    local saved = false
    if has_any_color then
        saved = _saveRawFB(fb)
        if saved then
            _adjustAreaColours(fb)
        end
    end
    if use_hq then
        inkview.PartialUpdateHQ(x, y, w, h)
    else
        inkview.PartialUpdate(x, y, w, h)
    end
    if saved then
        _restoreRawFB(fb)
    end
end

local function _updateFull(fb, x, y, w, h, dither)
    fb.debug("refresh: inkview full", x, y, w, h, dither)

    local use_hq, has_any_color = _shouldUseColorRefresh(
        fb, 0, 0, fb._vinfo.width, fb._vinfo.height, true
    )
    if use_hq then
        local saved = false
        if has_any_color then
            saved = _saveRawFB(fb)
            if saved then
                _adjustAreaColours(fb)
            end
        end
        inkview.FullUpdateHQ()
        if saved then
            _restoreRawFB(fb)
        end
        return
    end

    inkview.FullUpdate()
end

-- Preserve PR #2634 protection: firmware epdc_neon_* clobbers d8-d15 across screen updates
local function _probeNeonSymbol(hwconfig)
    return hwconfig.epdc_neon_0_step
end

local function _hasNeonEpdc()
    local ok, hwconfig = pcall(ffi.load, "hwconfig")
    if not ok then return false end
    pcall(ffi.cdef, "void epdc_neon_0_step(void);")
    return (pcall(_probeNeonSymbol, hwconfig))
end

if jit and jit.off and _hasNeonEpdc() then
    jit.off(_updatePartial)
    jit.off(_updateFull)
end

function Screen:refreshPartialImp(x, y, w, h, dither)
    _updatePartial(self, x, y, w, h, dither)
end

function Screen:refreshFlashPartialImp(x, y, w, h, dither)
    _updatePartial(self, x, y, w, h, dither)
end

function Screen:refreshUIImp(x, y, w, h, dither)
    _updatePartial(self, x, y, w, h, dither)
end

function Screen:refreshFlashUIImp(x, y, w, h, dither)
    _updatePartial(self, x, y, w, h, dither)
end

function Screen:refreshFullImp(x, y, w, h, dither)
    _updateFull(self, x, y, w, h, dither)
end

local orig_close = Screen.close
function Screen:close(reinit)
    _freeSavedFB()
    if orig_close then
        return orig_close(self, reinit)
    end
end
