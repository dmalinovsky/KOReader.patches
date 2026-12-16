-- User patch: Block-ratio HQ color threshold for PocketBook Color devices.
-- Place in koreader/patches/2-pb-color-ratio-refresh.lua
-- Boosts saturation for any color (even on PartialUpdate), while triggering
-- flashing PartialUpdateHQ only when colored 32x32 tiles cover >= 7.5% of the rect.

local Device = require("device")
if not Device:isPocketBook() or not Device:hasColorScreen() then
    return
end

local ffi = require("ffi")
local bit = require("bit")
local inkview = require("ffi/inkview")

local band = bit.band
local bxor = bit.bxor
local rshift = bit.rshift
local min = math.min
local floor = math.floor
local C = ffi.C
local IS_LE = ffi.abi("le")

local uint8pt_rodata = ffi.typeof("const uint8_t*")
local uint32pt_rodata = ffi.typeof("const uint32_t*")
local uintptr_t = ffi.typeof("uintptr_t")

pcall(ffi.cdef, "void *malloc(size_t size); void free(void *ptr);")

local COLOR_BLOCK_SIZE = 32
local COLOR_HQ_MIN_RATIO = 0.075

local Screen = Device.screen
if not Screen then
    return
end

local tile_hit_cap = 128
local tile_hit_buf = ffi.new("uint8_t[?]", tile_hit_cap)
local tile_hit_dirty_len = 0

local scratch_ptr = nil
local scratch_size = 0

local function _freeScratchBuffer()
    if scratch_ptr ~= nil then
        ffi.gc(scratch_ptr, nil)
        C.free(scratch_ptr)
        scratch_ptr = nil
        scratch_size = 0
    end
end

local function _saveRawBB(src_bb)
    local nbytes = tonumber(src_bb.stride) * tonumber(src_bb.h)
    if not nbytes or nbytes <= 0 then
        return nil, 0, false
    end
    if scratch_ptr == nil or scratch_size < nbytes then
        _freeScratchBuffer()
        local raw = C.malloc(nbytes)
        if raw ~= nil then
            scratch_ptr = ffi.gc(raw, C.free)
            scratch_size = nbytes
        end
    end
    if scratch_ptr ~= nil then
        ffi.copy(scratch_ptr, src_bb.data, nbytes)
        return scratch_ptr, nbytes, false
    end
    return src_bb:copy(), 0, true
end

local function _restoreRawBB(dst_bb, saved, nbytes, is_bb)
    if is_bb then
        if dst_bb.stride == saved.stride and dst_bb.h == saved.h then
            ffi.copy(dst_bb.data, saved.data, dst_bb.stride * dst_bb.h)
        else
            dst_bb:blitFullFrom(saved)
        end
        saved:free()
    else
        ffi.copy(dst_bb.data, saved, nbytes)
    end
end

local function _getPhysicalRect(fb, x, y, w, h)
    local bb = fb.full_bb or fb.bb
    x, y, w, h = bb:getBoundedRect(x, y, w, h)
    return bb:getPhysicalRect(x, y, w, h)
end

local function _analyzeColor32(u32, stride_u32, px, py, pw, ph, threshold_area, num_cols, full_cols, rem_w, last_col)
    local color_area = 0
    local has_any_color = false
    local y_limit = py + ph
    local row_toggle = pw > 1 and 1 or 0
    local step_u32 = stride_u32 * 2

    for by = py, y_limit - 1, COLOR_BLOCK_SIZE do
        local bh = min(COLOR_BLOCK_SIZE, y_limit - by)
        if tile_hit_dirty_len > 0 then
            ffi.fill(tile_hit_buf, tile_hit_dirty_len, 0)
            tile_hit_dirty_len = 0
        end
        local row_u32 = by * stride_u32 + px
        local row_shift = 0

        for _ = 1, bh, 2 do
            local row_end = row_u32 + pw - 1
            for idx = row_u32 + row_shift, row_end, 2 do
                local p = u32[idx]
                if band(bxor(p, rshift(p, 8)), 0xFFFF) ~= 0 then
                    local tc = rshift(idx - row_u32, 5)
                    if tile_hit_buf[tc] == 0 then
                        tile_hit_buf[tc] = 1
                        tile_hit_dirty_len = num_cols
                        has_any_color = true
                        color_area = color_area + (tc < full_cols and 32 or rem_w) * bh
                        if color_area >= threshold_area then
                            return true, true
                        end
                    end
                end
            end
            if rem_w == 1 and row_shift == 1 and tile_hit_buf[last_col] == 0 then
                local p = u32[row_end]
                if band(bxor(p, rshift(p, 8)), 0xFFFF) ~= 0 then
                    tile_hit_buf[last_col] = 1
                    tile_hit_dirty_len = num_cols
                    has_any_color = true
                    color_area = color_area + bh
                    if color_area >= threshold_area then
                        return true, true
                    end
                end
            end
            row_shift = row_toggle - row_shift
            row_u32 = row_u32 + step_u32
        end
    end

    return has_any_color, false
end

local function _analyzeColorBytes(base, stride, bpp, px, py, pw, ph, threshold_area, num_cols, full_cols, rem_w, last_col)
    local color_area = 0
    local has_any_color = false
    local y_limit = py + ph
    local step_x = bpp * 2
    local step_y = stride * 2
    local toggle_bytes = pw > 1 and bpp or 0
    local block_bytes = COLOR_BLOCK_SIZE * bpp
    local px_bytes = px * bpp
    local last_px_bytes = (pw - 1) * bpp

    for by = py, y_limit - 1, COLOR_BLOCK_SIZE do
        local bh = min(COLOR_BLOCK_SIZE, y_limit - by)
        if tile_hit_dirty_len > 0 then
            ffi.fill(tile_hit_buf, tile_hit_dirty_len, 0)
            tile_hit_dirty_len = 0
        end
        local row_start = by * stride + px_bytes
        local shift_bytes = 0

        for _ = 1, bh, 2 do
            local row_end = row_start + last_px_bytes
            for idx = row_start + shift_bytes, row_end, step_x do
                local r = base[idx]
                if r ~= base[idx + 1] or r ~= base[idx + 2] then
                    local tc = floor((idx - row_start) / block_bytes)
                    if tile_hit_buf[tc] == 0 then
                        tile_hit_buf[tc] = 1
                        tile_hit_dirty_len = num_cols
                        has_any_color = true
                        color_area = color_area + (tc < full_cols and 32 or rem_w) * bh
                        if color_area >= threshold_area then
                            return true, true
                        end
                    end
                end
            end
            if rem_w == 1 and shift_bytes ~= 0 and tile_hit_buf[last_col] == 0 then
                local r = base[row_end]
                if r ~= base[row_end + 1] or r ~= base[row_end + 2] then
                    tile_hit_buf[last_col] = 1
                    tile_hit_dirty_len = num_cols
                    has_any_color = true
                    color_area = color_area + bh
                    if color_area >= threshold_area then
                        return true, true
                    end
                end
            end
            shift_bytes = toggle_bytes - shift_bytes
            row_start = row_start + step_y
        end
    end

    return has_any_color, false
end

local function _analyzeColorInPhysicalRect(bb, px, py, pw, ph)
    if not bb or not bb.data or pw <= 0 or ph <= 0 then
        return false, false
    end
    local bpp = bb:getBytesPerPixel()
    if bpp ~= 3 and bpp ~= 4 then
        return false, false
    end

    local num_cols = rshift(pw + 31, 5)
    if num_cols > tile_hit_cap then
        tile_hit_cap = num_cols
        tile_hit_buf = ffi.new("uint8_t[?]", tile_hit_cap)
        tile_hit_dirty_len = 0
    end
    local full_cols = rshift(pw, 5)
    local rem_w = band(pw, 31)
    local last_col = num_cols - 1
    local threshold_area = (pw * ph) * COLOR_HQ_MIN_RATIO
    local stride = tonumber(bb.stride)

    if IS_LE and bpp == 4
        and band(tonumber(ffi.cast(uintptr_t, bb.data)), 3) == 0
        and band(stride, 3) == 0
    then
        return _analyzeColor32(
            ffi.cast(uint32pt_rodata, bb.data), rshift(stride, 2),
            px, py, pw, ph, threshold_area, num_cols, full_cols, rem_w, last_col
        )
    end

    return _analyzeColorBytes(
        ffi.cast(uint8pt_rodata, bb.data), stride, bpp,
        px, py, pw, ph, threshold_area, num_cols, full_cols, rem_w, last_col
    )
end

local function _shouldUseColorRefresh(fb, px, py, pw, ph, is_full)
    local bb = fb.full_bb or fb.bb
    local has_any_color, has_hq_color = _analyzeColorInPhysicalRect(bb, px, py, pw, ph)
    local is_page_sized = is_full or (pw * ph * 2) >= (bb.w * bb.h)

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
    local full_bb, saved, nbytes, is_bb
    if has_any_color then
        full_bb = fb.full_bb or fb.bb
        saved, nbytes, is_bb = _saveRawBB(full_bb)
        _adjustAreaColours(fb)
    end
    if use_hq then
        inkview.PartialUpdateHQ(x, y, w, h)
    else
        inkview.PartialUpdate(x, y, w, h)
    end
    if saved ~= nil then
        _restoreRawBB(full_bb, saved, nbytes, is_bb)
    end
end

local function _updateFull(fb, x, y, w, h, dither)
    fb.debug("refresh: inkview full", x, y, w, h, dither)

    local full_bb = fb.full_bb or fb.bb
    local use_hq, has_any_color = _shouldUseColorRefresh(
        fb, 0, 0, full_bb.w, full_bb.h, true
    )
    if use_hq then
        local saved, nbytes, is_bb
        if has_any_color then
            saved, nbytes, is_bb = _saveRawBB(full_bb)
            _adjustAreaColours(fb)
        end
        inkview.FullUpdateHQ()
        if saved ~= nil then
            _restoreRawBB(full_bb, saved, nbytes, is_bb)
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
    jit.off(_adjustAreaColours)
    jit.off(_updatePartial)
    jit.off(_updateFull)
end

local powerd = Device.getPowerDevice and Device:getPowerDevice()
if powerd and type(powerd.beforeSuspend) == "function" then
    local orig_beforeSuspend = powerd.beforeSuspend
    function powerd:beforeSuspend(...)
        _freeScratchBuffer()
        return orig_beforeSuspend(self, ...)
    end
end

if type(Screen.close) == "function" then
    local orig_screen_close = Screen.close
    function Screen:close(...)
        _freeScratchBuffer()
        return orig_screen_close(self, ...)
    end
end

local ok_ui, UIManager = pcall(require, "ui/uimanager")
if ok_ui and UIManager and type(UIManager.quit) == "function" then
    local orig_quit = UIManager.quit
    function UIManager:quit(...)
        _freeScratchBuffer()
        return orig_quit(self, ...)
    end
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
