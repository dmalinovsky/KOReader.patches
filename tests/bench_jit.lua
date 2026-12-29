local src = debug.getinfo(1, "S").source or ""
if src:sub(1, 1) == "@" then src = src:sub(2) end
local repo_root = src:match("^(.*)/tests/bench_jit%.lua$")
if not repo_root or repo_root == "" then
    repo_root = (src == "bench_jit.lua" or src == "./bench_jit.lua") and ".." or "."
end
package.path = repo_root .. "/?.lua;" .. repo_root .. "/tests/?.lua;" .. package.path

local ffi = require("ffi")
local mocks = require("tests.mocks")

local function origAnalyzeColor(bb, px, py, pw, ph)
    if not bb or pw <= 0 or ph <= 0 then return false, false end
    local bpp = bb:getBytesPerPixel()
    if bpp ~= 3 and bpp ~= 4 then return false, false end
    local base = ffi.cast("const uint8_t*", bb.data)
    local stride = tonumber(bb.stride)
    local threshold_area = (pw * ph) * 0.075
    local color_area = 0
    local has_any_color = false
    local step_x = bpp * 2
    local step_y = stride * 2
    local x_limit = px + pw
    local y_limit = py + ph
    local min = math.min

    for by = py, y_limit - 1, 32 do
        local bh = min(32, y_limit - by)
        for bx = px, x_limit - 1, 32 do
            local bw = min(32, x_limit - bx)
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
                if block_has_color then break end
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

local function benchColorScan(bpp, colored)
    local state = mocks.reset({ bpp = bpp, w = 1404, h = 1872, use_viewport = false })
    local Device = require("device")
    local Screen = Device.screen
    local inkview = require("ffi/inkview")
    -- Keep inkview calls pure counters during tight micro-benchmark
    inkview.FullUpdate = function() end
    inkview.FullUpdateHQ = function() end
    inkview.adjustAreaDefault = function() end

    mocks.loadPatch("2-pb-color-ratio-refresh.lua")

    ffi.fill(Screen.full_bb.data, Screen.full_bb.stride * Screen.full_bb.h, 0xCC)
    if colored then
        -- Color top ~10% of rows
        for y = 0, 190, 32 do
            for x = 0, 1403, 32 do
                mocks.setPixelRGB(Screen.full_bb, x, y, 220, 40, 20)
            end
        end
    end

    local function runOrigFull()
        local has_any, has_hq = origAnalyzeColor(Screen.full_bb, 0, 0, 1404, 1872)
        if has_any or has_hq then
            local saved = Screen.full_bb:copy()
            inkview.adjustAreaDefault()
            inkview.FullUpdateHQ()
            ffi.copy(Screen.full_bb.data, saved.data, Screen.full_bb.stride * Screen.full_bb.h)
            saved:free()
        else
            inkview.FullUpdate()
        end
    end

    local iters = colored and 100 or 40
    -- Warmup
    for _ = 1, 5 do
        Screen.panel_has_color = false
        runOrigFull()
        Screen.panel_has_color = false
        Screen:refreshFullImp(0, 0, 1404, 1872, false)
    end

    local t0 = os.clock()
    for _ = 1, iters do
        runOrigFull()
    end
    local orig_ms = (os.clock() - t0) * 1000 / iters

    local t1 = os.clock()
    for _ = 1, iters do
        Screen.panel_has_color = false
        Screen:refreshFullImp(0, 0, 1404, 1872, false)
    end
    local opt_ms = (os.clock() - t1) * 1000 / iters

    local speedup = orig_ms / math.max(opt_ms, 1e-6)
    print(string.format("[BENCH] ColorScan bpp=%d (%s, 1404x1872): orig=%.3f ms/call, opt=%.3f ms/call (%.2fx)",
        bpp, colored and "10% color + copy/restore" or "pure B&W", orig_ms, opt_ms, speedup))
end

local function benchHeader()
    local state = mocks.reset({
        scale_factor = 2,
        initial_settings = {
            custom_header = {
                enabled = true,
                items = { "time", "battery", "spacer", "title", "spacer", "page_progress", "percentage" },
                show_progress_bar = true,
                progress_bar_height = 4,
                chapter_markers = "main",
                title_max_width = 50,
            },
        },
    })
    mocks.loadPatch("2-reader-header.lua")

    local ReaderView = require("apps/reader/modules/readerview")
    local toc = {}
    for i = 1, 30 do
        toc[i] = { depth = 1, page = i * 30 }
    end
    local view = ReaderView:new{
        state = { page = 1 },
        dialog = {},
        ui = {
            dialog = {},
            doc_props = { display_title = "Sample Long Book Title for Header Benchmark", authors = "Author" },
            document = {
                getPageCount = function() return 1000 end,
            },
            toc = {
                toc = nil,
                fillToc = function(self)
                    state.counts.get_toc = state.counts.get_toc + 1
                    self.toc = toc
                end,
            },
            view = {
                footer = { pageno = 1, pages = 1000, percent_finished = 0.001 },
            },
        },
    }
    view.ui.dialog = view.dialog

    -- Warmup
    local noop_bb = { paintRect = function() end }
    for i = 1, 20 do
        view.state.page = i
        view.ui.view.footer.pageno = i
        view.ui.view.footer.percent_finished = i / 1000
        view:paintTo(noop_bb, 0, 0)
    end

    state.counts.text_new = 0
    state.counts.get_toc = 0
    state.painted_texts = {}
    state.painted_pbs = {}
    -- Replace painted capture tables with no-op recording during GC benchmark
    local orig_text_paint = getmetatable(view._header_cache.text_slots[1].widget).__index.paintTo
    getmetatable(view._header_cache.text_slots[1].widget).__index.paintTo = function() end
    local orig_pb_paint = getmetatable(view._header_cache.progress_bar).__index.paintTo
    getmetatable(view._header_cache.progress_bar).__index.paintTo = function() end

    collectgarbage("collect")
    collectgarbage("stop")
    local mem_before = collectgarbage("count")
    local t0 = os.clock()
    local iters = 1000
    for i = 1, iters do
        local p = (i % 1000) + 1
        view.state.page = p
        view.ui.view.footer.pageno = p
        view.ui.view.footer.percent_finished = p / 1000
        view:paintTo(noop_bb, 0, 0)
    end
    local dt_ms = (os.clock() - t0) * 1000
    local mem_after = collectgarbage("count")
    collectgarbage("restart")

    getmetatable(view._header_cache.text_slots[1].widget).__index.paintTo = orig_text_paint
    getmetatable(view._header_cache.progress_bar).__index.paintTo = orig_pb_paint

    print(string.format("[BENCH] Header 1000 page turns: total=%.2f ms (%.4f ms/turn), alloc=%.2f KiB total (%.3f KiB/turn), text_new=%d, getToc=%d",
        dt_ms, dt_ms / iters, mem_after - mem_before, (mem_after - mem_before) / iters,
        state.counts.text_new, state.counts.get_toc))
end

benchColorScan(4, false)
benchColorScan(4, true)
benchColorScan(3, false)
benchColorScan(3, true)
benchHeader()
