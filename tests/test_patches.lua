local ffi = require("ffi")
local mocks = require("tests.mocks")

local M = {}

local function origAnalyzeColor(bb, px, py, pw, ph)
    if not bb or pw <= 0 or ph <= 0 then
        return false, false
    end
    local bpp = bb:getBytesPerPixel()
    if bpp ~= 3 and bpp ~= 4 then
        return false, false
    end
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

function M.run()
    local passed = 0
    local function check(cond, msg)
        if not cond then
            error("TEST FAIL: " .. msg, 2)
        end
        passed = passed + 1
    end

    -- 1. 2-pb-frontlight-sync.lua
    do
        local state = mocks.reset()
        local Device = require("device")
        local powerd = Device:getPowerDevice()
        mocks.loadPatch("2-pb-frontlight-sync.lua")

        check(#state.tasks == 0, "frontlight-sync must not schedule an idle poll timer")
        check(powerd:isFrontlightOn() == true, "initial frontlight state is on")

        -- waitEvent caps nil or >2.0s deadlines to now + 2.0s while preserving shorter deadlines
        Device.input:waitEvent(1000000, nil)
        check(state.last_wait_deadline == 3000000, "waitEvent caps nil deadline to now + 2.0s")
        Device.input:waitEvent(1000000, 61000000)
        check(state.last_wait_deadline == 3000000, "waitEvent caps >2.0s deadline to now + 2.0s")
        Device.input:waitEvent(1000000, 1500000)
        check(state.last_wait_deadline == 1500000, "waitEvent preserves shorter deadline")

        -- Hardware frontlight toggle off -> detected on waitEvent return without re-entering wrapper
        state.inkview_state.fl_enabled = 0
        Device.input:waitEvent(state.now_us, nil)
        check(state.counts.state_changed == 1, "waitEvent detects frontlight off and calls orig_stateChanged once")
        check(powerd:isFrontlightOn() == false, "frontlight is now off")
        check(#state.tasks == 0, "frontlight off detection leaves 0 idle tasks")

        -- Hardware frontlight toggle on
        state.inkview_state.fl_enabled = 1
        Device.input:waitEvent(state.now_us, nil)
        check(state.counts.state_changed == 2, "waitEvent detects frontlight on")

        -- Intensity/warmth changes alone should not trigger frontlight-sync broadcasts
        state.inkview_state.fl_state = 85
        state.inkview_state.fl_color = 60
        Device.input:waitEvent(state.now_us, nil)
        check(state.counts.state_changed == 2, "waitEvent ignores intensity/warmth changes when on/off unchanged")

        -- Inactive / keylocked skips polling
        state.inkview_state.task_active = 0
        state.inkview_state.fl_enabled = 0
        Device.input:waitEvent(state.now_us, nil)
        check(state.counts.state_changed == 2, "poll skipped while task inactive")
        state.inkview_state.task_active = 1
        state.inkview_state.keylock = 1
        Device.input:waitEvent(state.now_us, nil)
        check(state.counts.state_changed == 2, "poll skipped while keylocked")

        -- Suspend stops deadline capping and polling; Resume syncs BEFORE broadcasting Resume
        state.inkview_state.keylock = 0
        powerd:beforeSuspend()
        check(#state.tasks == 0, "beforeSuspend leaves 0 scheduled tasks")
        Device.input:waitEvent(1000000, nil)
        check(state.last_wait_deadline == nil, "beforeSuspend skips waitEvent deadline cap while suspended")
        check(state.counts.state_changed == 2, "no poll fires while suspended")

        local resume_saw_on = nil
        table.insert(state.listeners, {
            onResume = function()
                resume_saw_on = powerd:isFrontlightOn()
            end,
        })
        state.inkview_state.fl_enabled = 1
        powerd:afterResume()
        check(resume_saw_on == true, "afterResume sees up-to-date frontlight state during Resume")
        check(#state.tasks == 0, "afterResume does not arm an idle poll timer")
        local before_poll_sc = state.counts.state_changed
        Device.input:waitEvent(state.now_us, nil)
        check(state.counts.state_changed == before_poll_sc, "no duplicate stateChanged after resume resync")

        local function simulateAutostandbyWake(sec, ret_events, on_wake)
            state.wait_event_handler = function()
                state.boot_offset_us = state.boot_offset_us + math.floor(sec * 1000000 + 0.5)
                if on_wake then
                    on_wake()
                end
                return ret_events
            end
            local evs = Device.input:waitEvent(state.now_us, nil)
            state.wait_event_handler = nil
            return evs
        end

        -- 1. Immediate toggle during autostandby wake
        local sc = state.counts.state_changed
        simulateAutostandbyWake(10.0, nil, function()
            state.inkview_state.fl_enabled = 0
        end)
        check(state.counts.state_changed == sc + 1, "autostandby wake detects immediate frontlight off toggle")
        check(powerd:isFrontlightOn() == false, "autostandby wake sees frontlight off")
        check(state.standby_prevent_count == 0, "immediate wake detection does not hold standby")
        check(#state.tasks == 0, "immediate wake detection leaves 0 idle tasks")

        -- 2. Delayed long-press toggle caught by wake burst without manual preventStandby broadcasts
        sc = state.counts.state_changed
        simulateAutostandbyWake(10.0, nil)
        check(state.counts.state_changed == sc, "eventless wake without change does not fire stateChanged yet")
        check(state.standby_prevent_count == 0, "eventless wake relies on PR #16604 instead of manual preventStandby")
        check(#state.tasks == 1 and state.tasks[1].sec == 0.5, "eventless wake arms 0.5s burst poll")
        mocks.advanceTime(0.5)
        check(state.counts.state_changed == sc, "first burst tick waits while toggle in progress")
        check(state.standby_prevent_count == 0, "standby_prevent_count stays 0 during burst")
        state.inkview_state.fl_enabled = 1
        mocks.advanceTime(0.5)
        check(state.counts.state_changed == sc + 1, "delayed toggle detected at 1.0s burst tick")
        check(powerd:isFrontlightOn() == true, "delayed toggle sees frontlight on")
        check(state.standby_prevent_count == 0, "standby_prevent_count stays 0 after detection")
        check(#state.tasks == 0, "delayed detection leaves 0 idle tasks")

        -- 3. False wake (no toggle) expires cleanly after 4 burst checks
        sc = state.counts.state_changed
        simulateAutostandbyWake(10.0, nil)
        check(#state.tasks == 1, "false wake arms burst poll")
        mocks.advanceTime(2.0)
        check(state.counts.state_changed == sc, "false wake does not emit spurious stateChanged")
        check(state.standby_prevent_count == 0, "false wake emits no preventStandby")
        check(#state.tasks == 0, "false wake leaves 0 idle tasks")

        -- 4. Input-event wake does not arm burst
        sc = state.counts.state_changed
        local evs = simulateAutostandbyWake(10.0, { "Tap" })
        check(evs and evs[1] == "Tap", "waitEvent preserves returned input events")
        check(state.standby_prevent_count == 0, "input-event wake does not hold standby")
        check(state.counts.state_changed == sc and #state.tasks == 0,
            "input-event wake leaves 0 idle tasks")

        -- 5. beforeSuspend mid-burst unschedules polling
        simulateAutostandbyWake(10.0, nil)
        check(#state.tasks == 1, "pre-suspend wake burst armed")
        powerd:beforeSuspend()
        check(state.standby_prevent_count == 0 and #state.tasks == 0,
            "beforeSuspend mid-burst unschedules polling")
        simulateAutostandbyWake(10.0, nil)
        check(state.standby_prevent_count == 0 and #state.tasks == 0,
            "eventless waitEvent while suspended does not start wake burst")
        powerd:afterResume()
        check(state.standby_prevent_count == 0 and #state.tasks == 0,
            "afterResume leaves 0 idle tasks cleanly")

        -- 6. KOReader powerd:stateChanged() mid-burst stops wake burst cleanly
        simulateAutostandbyWake(10.0, nil)
        check(#state.tasks == 1 and state.standby_prevent_count == 0, "burst armed before KOReader toggle")
        state.inkview_state.fl_enabled = 0
        powerd:stateChanged()
        check(state.standby_prevent_count == 0, "powerd:stateChanged mid-burst leaves standby_prevent_count at 0")
        check(#state.tasks == 0, "powerd:stateChanged mid-burst leaves 0 idle tasks")
    end

    -- 2. 2-pb-color-ratio-refresh.lua
    do
        for _, bpp in ipairs({ 4, 3 }) do
            local state = mocks.reset({ bpp = bpp, w = 260, h = 260, use_viewport = false })
            local Device = require("device")
            local Screen = Device.screen
            mocks.loadPatch("2-pb-color-ratio-refresh.lua")

            local cases = {
                { name = "bw_full", px = 0, py = 0, pw = 260, ph = 260, pts = {} },
                { name = "single_px", px = 0, py = 0, pw = 260, ph = 260, pts = { { 10, 10 } } },
                { name = "rem1_even_row", px = 0, py = 0, pw = 33, ph = 32, pts = { { 32, 0 } } },
                { name = "rem1_odd_row", px = 0, py = 0, pw = 33, ph = 32, pts = { { 32, 2 } } },
                { name = "pw1_odd_row", px = 5, py = 7, pw = 1, ph = 10, pts = { { 5, 9 } } },
                { name = "below_thresh", px = 0, py = 0, pw = 128, ph = 128, pts = { { 0, 0 } } },
                { name = "above_thresh", px = 0, py = 0, pw = 128, ph = 128, pts = { { 0, 0 }, { 32, 0 } } },
                { name = "subrect_offset", px = 17, py = 19, pw = 97, ph = 97, pts = { { 17 + 96, 19 + 4 } } },
            }

            for _, c in ipairs(cases) do
                ffi.fill(Screen.bb.data, Screen.bb.stride * Screen.bb.h, 0xCC)
                for _, pt in ipairs(c.pts) do
                    mocks.setPixelRGB(Screen.bb, pt[1], pt[2], 250, 10, 10)
                end

                local exp_any, exp_hq = origAnalyzeColor(Screen.bb, c.px, c.py, c.pw, c.ph)
                Screen.panel_has_color = false
                state.inkview_calls = {}
                Screen:refreshPartialImp(c.px, c.py, c.pw, c.ph, false)

                local saw_adjust, saw_hq = false, false
                local adjust_call = nil
                for _, call in ipairs(state.inkview_calls) do
                    if call.fn == "adjustAreaDefault" then
                        saw_adjust = true
                        adjust_call = call
                    end
                    if call.fn == "PartialUpdateHQ" then saw_hq = true end
                end
                check(saw_adjust == exp_any, string.format("bpp=%d case=%s has_any_color mismatch", bpp, c.name))
                check(saw_hq == exp_hq, string.format("bpp=%d case=%s has_hq_color mismatch", bpp, c.name))

                -- Verify adjustAreaDefault buffer mutations were cleanly restored
                local raw_p = ffi.cast("uint8_t*", Screen.bb.data)
                if not (#c.pts > 0 and c.pts[1][1] == 0 and c.pts[1][2] == 0) then
                    check(raw_p[0] == 0xCC, string.format("bpp=%d case=%s raw fb not restored", bpp, c.name))
                else
                    check(raw_p[0] == 250, string.format("bpp=%d case=%s colored pixel 0 not restored", bpp, c.name))
                end
                if adjust_call then
                    local band_off = tonumber(ffi.cast("uint8_t*", adjust_call.data) - raw_p)
                    local expected_b0 = (band_off == 0 and #c.pts > 0 and c.pts[1][1] == 0 and c.pts[1][2] == 0) and 250 or 0xCC
                    check(raw_p[band_off] == expected_b0, string.format("bpp=%d case=%s band start byte not restored", bpp, c.name))
                end
            end

            local stride = tonumber(Screen.bb.stride)
            local raw_base = ffi.cast("uint8_t*", Screen.bb.data)
            local hq_pts = { { 11, 201 } }
            for bx = 0, 224, 32 do
                hq_pts[#hq_pts + 1] = { bx, 60 }
                hq_pts[#hq_pts + 1] = { bx, 96 }
            end
            local band_cases = {
                { name = "header", pts = { { 10, 20 }, { 10, 40 } }, y = 18, y_end = 42, hq = false },
                { name = "top_edge", pts = { { 4, 0 } }, y = 0, y_end = 2, hq = false },
                { name = "bottom_edge", pts = { { 5, 258 }, { 5, 259 } }, y = 252, y_end = 260, hq = false },
                { name = "hq_early_exit", pts = hq_pts, y = 54, y_end = 203, hq = true },
                { name = "same_tile", pts = { { 5, 6 }, { 4, 28 } }, y = 0, y_end = 30, hq = false },
            }
            for _, bc in ipairs(band_cases) do
                ffi.fill(Screen.bb.data, stride * Screen.bb.h, 0xCC)
                for _, pt in ipairs(bc.pts) do
                    mocks.setPixelRGB(Screen.bb, pt[1], pt[2], 250, 10, 10)
                end
                Screen.panel_has_color = false
                state.inkview_calls = {}
                Screen:refreshPartialImp(0, 0, 260, 260, false)
                local adj, saw_hq_band = nil, false
                for _, call in ipairs(state.inkview_calls) do
                    if call.fn == "adjustAreaDefault" then adj = call end
                    if call.fn == "PartialUpdateHQ" then saw_hq_band = true end
                end
                check(adj ~= nil, string.format("bpp=%d band=%s missing adjustAreaDefault", bpp, bc.name))
                check(saw_hq_band == bc.hq, string.format("bpp=%d band=%s HQ mismatch", bpp, bc.name))
                local got_y = tonumber(ffi.cast("uint8_t*", adj.data) - raw_base) / stride
                check(got_y == bc.y, string.format("bpp=%d band=%s y expected %d, got %d", bpp, bc.name, bc.y, got_y))
                check(got_y + adj.vh == bc.y_end, string.format("bpp=%d band=%s end expected %d, got %d", bpp, bc.name, bc.y_end, got_y + adj.vh))
                check(adj.vw == 260, string.format("bpp=%d band=%s vw expected 260, got %d", bpp, bc.name, adj.vw))
                check(raw_base[bc.y * stride] == 0xCC, string.format("bpp=%d band=%s start byte not restored", bpp, bc.name))
            end

            -- Verify early exit does not leak stale tile_hit_buf bits into a subsequent smaller scan
            ffi.fill(Screen.bb.data, Screen.bb.stride * Screen.bb.h, 0xCC)
            mocks.setPixelRGB(Screen.bb, 0, 0, 250, 10, 10)
            mocks.setPixelRGB(Screen.bb, 32, 0, 250, 10, 10)
            Screen.panel_has_color = false
            Screen:refreshPartialImp(0, 0, 128, 128, false) -- triggers early return true, true
            ffi.fill(Screen.bb.data, Screen.bb.stride * Screen.bb.h, 0xCC)
            mocks.setPixelRGB(Screen.bb, 64, 0, 250, 10, 10) -- 1 tile of 16 (< 7.5%)
            Screen.panel_has_color = false
            state.inkview_calls = {}
            Screen:refreshPartialImp(0, 0, 128, 128, false)
            local hq_after_early = false
            for _, call in ipairs(state.inkview_calls) do
                if call.fn == "PartialUpdateHQ" then hq_after_early = true end
            end
            check(hq_after_early == false, string.format("bpp=%d early-exit tile buffer cleared cleanly", bpp))

            -- Verify reusable C scratch buffer avoids full_bb:copy() allocations and survives suspend/close/quit cleanup
            local bb_copies_before = state.counts.bb_copy
            mocks.setPixelRGB(Screen.bb, 10, 10, 200, 10, 10)
            Screen:refreshPartialImp(0, 0, 100, 100, false)
            Screen:refreshFullImp(0, 0, 260, 260, false)
            check(state.counts.bb_copy == bb_copies_before, "reusable C scratch buffer avoids full_bb:copy()")

            Device:getPowerDevice():beforeSuspend()
            Screen:refreshPartialImp(0, 0, 100, 100, false)
            Screen:close()
            Screen:refreshPartialImp(0, 0, 100, 100, false)
            check(state.counts.before_suspend >= 1 and state.counts.screen_close >= 1,
                "cleanup hooks preserve original methods")
        end

        -- Verify NEON epdc jit.off protects _adjustAreaColours, _updatePartial, _updateFull
        mocks.reset()
        local orig_ffi_load = ffi.load
        local orig_jit_off = jit.off
        local disabled_fns = {}
        ffi.load = function(name)
            if name == "hwconfig" then
                return { epdc_neon_0_step = function() end }
            end
            return orig_ffi_load(name)
        end
        jit.off = function(fn)
            table.insert(disabled_fns, fn)
        end
        local ok_neon, err_neon = pcall(mocks.loadPatch, "2-pb-color-ratio-refresh.lua")
        ffi.load = orig_ffi_load
        jit.off = orig_jit_off
        check(ok_neon, "NEON epdc patch load failed: " .. tostring(err_neon))
        check(#disabled_fns == 3, "expected 3 functions marked jit.off for NEON EPDC, got " .. #disabled_fns)
    end

    -- 3. 2-reader-header.lua + integration with 2-pb-frontlight-sync.lua
    do
        local state = mocks.reset({
            scale_factor = 2,
            initial_settings = {
                custom_header = {
                    enabled = true,
                    items = { "title", "spacer", "mem_usage", "frontlight", "percentage" },
                    show_progress_bar = true,
                    progress_bar_height = 6,
                    follow_book_margins = true,
                    title_max_width = 10,
                    progress_bar_read_color = "#3aF",
                    progress_bar_unread_color = "#BDBDBD",
                    progress_bar_marker_color = "#111",
                },
            },
        })
        -- Provide minimal /proc/self/statm compatibility check (exists on Linux, fallback if needed)
        mocks.loadPatch("2-pb-frontlight-sync.lua")
        mocks.loadPatch("2-reader-header.lua")

        local ReaderView = require("apps/reader/modules/readerview")
        local ReaderMenu = require("apps/reader/modules/readermenu")
        local UIManager = require("ui/uimanager")

        local view = ReaderView:new{
            state = { page = 12 },
            dialog = {},
            document = {
                getPageMargins = function() return { left = 40, right = 12 } end,
            },
            ui = {
                dialog = nil,
                doc_props = { display_title = "Мир абвгдежз Р long title suffix", authors = "Author One\nAuthor Two\nAuthor Three" },
                doc_settings = { data = { doc_pages = 5 } }, -- intentionally stale (< 12)
                document = {
                    getPageCount = function() return 100 end,
                },
                toc = {
                    toc = nil,
                    fillToc = function(self)
                        state.counts.get_toc = state.counts.get_toc + 1
                        self.toc = { { depth = 1, page = 10 }, { depth = 1, page = 50 } }
                    end,
                    getChapterPagesDone = function() return 20 end,
                    getChapterPageCount = function() return 10 end,
                    getChapterPagesLeft = function() return 0 end,
                    getTocTitleByPage = function() return "Ch 1" end,
                },
                view = {
                    footer = { pageno = 12, pages = 100, percent_finished = 0.12 },
                },
            },
        }
        view.ui.dialog = view.dialog
        table.insert(state.listeners, view)

        -- Paint once and verify all header fixes
        view:paintTo(nil, 0, 0)

        -- Check #RGB expansion -> fillcolor r=0x33, g=0xaa, b=0xFF, bordercolor r=0x11
        check(#state.painted_pbs == 1, "progress bar painted once")
        local pb = state.painted_pbs[1]
        check(pb.fillcolor.r == 0x33 and pb.fillcolor.g == 0xaa and pb.fillcolor.b == 0xFF,
            "#RGB hex color expanded to #RRGGBB")
        check(pb.bordercolor.r == 0x11, "#111 marker color expanded")
        -- Check asymmetric book margins (left=40, right=12, width=1398 -> pb.x=40, pb.w=1346)
        check(pb.x == 40 and pb.w == 1346, "progress bar respects asymmetric book margins")
        check(state.painted_texts[1].x == 40, "left text starts at asymmetric left_margin=40")
        local last_txt = state.painted_texts[#state.painted_texts]
        check(last_txt.x + last_txt.w == 1398 - 12, "right text ends cleanly at right_margin=12")
        -- Check scaled pb height reflected in last_h (6 * scale 2 = 12)
        local expected_h = 2 + state.painted_texts[1].h + 2 + 12
        check(pb.h == 12 and view._header_cache.last_h == expected_h, "total_h uses scaled pb height")
        -- Check UTF-8 truncation did NOT corrupt Cyrillic Р (D0 A0)
        local title_painted = state.painted_texts[1].text
        check(title_painted:find("Р…", 1, true) ~= nil, "UTF-8 Cyrillic Р preserved cleanly before ellipsis")
        -- Check authoritative page count (12 / 100 -> 12%, not stale 5 -> 240%)
        check(last_txt.text:find("(12%)", 1, true) ~= nil, "authoritative page count used for percentage")
        -- Check mem_usage icon
        check(last_txt.text:find("\u{00A0}", 1, true) ~= nil and last_txt.text:find("MiB", 1, true) ~= nil,
            "mem_usage includes icon by default")

        -- Verify fitText slot caching: 9 more identical paints allocate 0 new TextWidgets!
        local new_after_first = state.counts.text_new
        for _ = 1, 9 do
            view:paintTo(nil, 0, 0)
        end
        check(state.counts.text_new == new_after_first, "unchanged header paints reuse cached TextWidgets (0 allocations)")

        -- Recursive paintTo only draws header once
        local pb_before_rec = state.counts.pb_paint
        ReaderView.recurse_once = true
        view:paintTo(nil, 0, 0)
        check(state.counts.pb_paint == pb_before_rec + 1, "recursive paintTo paints header only once")

        -- Cross-patch test: hardware frontlight toggle via 2-pb-frontlight-sync triggers narrow dirty repaint
        local Device = require("device")
        state.dirty_calls = {}
        state.inkview_state.fl_enabled = 0
        Device.input:waitEvent(state.now_us, nil)
        check(#state.dirty_calls == 1 and state.dirty_calls[1].region ~= nil,
            "frontlight-sync triggers narrow header-strip setDirty in 2-reader-header")
        check(state.dirty_calls[1].region.h == expected_h, "dirty region height matches header last_h")

        state.painted_texts = {}
        view:paintTo(nil, 0, 0)
        check(state.painted_texts[#state.painted_texts].text:find("☼Off", 1, true) ~= nil,
            "repainted header shows updated frontlight Off state")

        -- Check author menu has NO dead Hide icon toggle
        local menu = ReaderMenu:new{ menu_items = {}, view = view }
        menu:setUpdateItemTable()
        local header_items_sub = menu.menu_items.header_settings.sub_item_table[1].sub_item_table
        local author_entry
        for _, it in ipairs(header_items_sub) do
            if it.text == "Book author" then author_entry = it break end
        end
        check(author_entry ~= nil and #author_entry.sub_item_table == 2,
            "author submenu has exactly Enable/disable and Max authors (no dead Hide icon)")

        -- Check onCloseWidget frees cached widgets
        view:onCloseWidget()
        check(view._header_cache == nil and state.counts.pb_free >= 1 and state.counts.text_free == state.counts.text_new,
            "onCloseWidget frees all cached TextWidgets and ProgressWidget")

        -- Verify CreDocument:setPageMargins adds exact header_h once without extra TextWidget allocations
        local CreDocument = require("document/credocument")
        local ReaderDogear = require("apps/reader/modules/readerdogear")
        local cre_doc = CreDocument:new{ _header_height = 0 }
        local text_before_margin = state.counts.text_new
        cre_doc:setPageMargins(10, 20, 10, 20)
        local text_after_first_margin = state.counts.text_new
        local pm = cre_doc:getPageMargins()
        check(pm.left == 10 and pm.top == 20 + expected_h and pm.right == 10 and pm.bottom == 20,
            "CreDocument:setPageMargins adds exact header height to top margin")
        check(cre_doc._header_reserved_h == expected_h, "CreDocument records reserved header height")
        cre_doc:setPageMargins(10, 20, 10, 20)
        check(cre_doc:getPageMargins().top == 20 + expected_h,
            "repeated setPageMargins does not double-add header height")
        check(state.counts.text_new == text_after_first_margin and state.counts.text_free == state.counts.text_new,
            "cached line height avoids extra TextWidget allocations and frees temporary measurement widget")
        check(text_after_first_margin <= text_before_margin + 1, "at most one temporary measurement TextWidget")

        -- Verify ReaderDogear shifts down below custom header in reflowable page mode only
        cre_doc._header_height = 15
        local dogear = ReaderDogear:new{
            ui = { rolling = true, document = cre_doc },
            view = { view_mode = "page" },
        }
        dogear:updateDogearOffset()
        check(dogear.dogear_y_offset == 15 + expected_h
            and dogear.top_pad.width == 15 + expected_h
            and dogear[1].dimen.h == 15 + expected_h + dogear.dogear_size
            and dogear.vgroup.reset_count == 2,
            "ReaderDogear shifts below custom header in reflowable page mode")
        dogear:updateDogearOffset()
        check(dogear.dogear_y_offset == 15 + expected_h, "repeated updateDogearOffset does not double-shift")
        dogear.view.view_mode = "scroll"
        dogear:updateDogearOffset()
        check(dogear.dogear_y_offset == 0 and dogear.top_pad.width == 0 and dogear[1].dimen.h == dogear.dogear_size,
            "ReaderDogear resets offset to 0 in scroll mode")
        dogear.view.view_mode = "page"
        dogear.ui.rolling = false
        dogear.dogear_y_offset = 7
        dogear:updateDogearOffset()
        check(dogear.dogear_y_offset == 7, "ReaderDogear skips non-reflowable documents")

        -- Verify ReaderMenu height-changing options reflow margins + dogear while non-height options only dirty UI
        local function findMenuItem(items_tbl, label)
            for _, entry in ipairs(items_tbl) do
                if entry.text == label or (entry.text_func and entry.text_func():find(label, 1, true)) then
                    return entry
                end
            end
        end

        cre_doc._header_height = 0
        cre_doc:setPageMargins(20, 30, 20, 30)
        local set_margin_events = {}
        local Screen = require("device").screen
        local menu_ui = {
            dialog = {},
            document = cre_doc,
            rolling = true,
            typeset = { unscaled_margins = { 10, 15, 10, 15 } },
            handleEvent = function(_, ev)
                if ev.name == "SetPageMargins" then
                    local m = ev.args[1]
                    table.insert(set_margin_events, m)
                    cre_doc:setPageMargins(
                        Screen:scaleBySize(m[1]),
                        Screen:scaleBySize(m[2]),
                        Screen:scaleBySize(m[3]),
                        Screen:scaleBySize(m[4])
                    )
                end
            end,
        }
        local menu_view = { view_mode = "page" }
        menu_view.dogear = ReaderDogear:new{ ui = menu_ui, view = menu_view }
        menu_ui.view = menu_view
        local reflow_menu = ReaderMenu:new{ menu_items = {}, view = menu_view, ui = menu_ui }
        reflow_menu:setUpdateItemTable()
        local menu_inst = { updateItems = function() end }

        local margins_sub = findMenuItem(reflow_menu.menu_items.header_settings.sub_item_table, "Margins").sub_item_table
        local follow_item = findMenuItem(margins_sub, "Follow book margins")
        state.dirty_calls = {}
        follow_item.callback(menu_inst)
        check(#set_margin_events == 0 and #state.dirty_calls == 1,
            "non-height option emits 0 SetPageMargins events and dirties dialog")

        reflow_menu.menu_items.header_toggle.callback(menu_inst)
        check(#set_margin_events == 1 and cre_doc:getPageMargins().top == 30 and cre_doc._header_reserved_h == 0
            and menu_view.dogear.dogear_y_offset == 0,
            "disabling header reclaims top margin and resets dogear offset")

        reflow_menu.menu_items.header_toggle.callback(menu_inst)
        check(#set_margin_events == 2 and cre_doc:getPageMargins().top == 30 + expected_h
            and menu_view.dogear.dogear_y_offset == expected_h,
            "re-enabling header restores top margin and dogear offset")

        local pb_sub = findMenuItem(reflow_menu.menu_items.header_settings.sub_item_table, "Progress bar").sub_item_table
        local show_pb_item = findMenuItem(pb_sub, "Show progress bar")
        local h_no_pb = 2 + state.painted_texts[1].h
        show_pb_item.callback(menu_inst)
        check(#set_margin_events == 3 and cre_doc:getPageMargins().top == 30 + h_no_pb
            and menu_view.dogear.dogear_y_offset == h_no_pb,
            "hiding progress bar updates reserved top margin and dogear offset")
        show_pb_item.callback(menu_inst)
        check(#set_margin_events == 4 and cre_doc:getPageMargins().top == 30 + expected_h,
            "showing progress bar restores full header top margin")

        local font_sub = findMenuItem(reflow_menu.menu_items.header_settings.sub_item_table, "Font settings").sub_item_table
        local font_size_item = findMenuItem(font_sub, "Font size")
        font_size_item.callback(menu_inst)
        local sw = state.shown_widgets[#state.shown_widgets]
        sw.value = 20
        sw.callback(sw)
        local expected_h_20 = 2 + math.floor(20 * 1.4) + 2 + 12
        check(#set_margin_events == 5 and cre_doc:getPageMargins().top == 30 + expected_h_20
            and menu_view.dogear.dogear_y_offset == expected_h_20,
            "changing header font size reflows top margin and shifts dogear")
        check(state.counts.text_free == state.counts.text_new,
            "font size height re-measurement frees temporary TextWidget")

        -- Fixed-layout (ui.typeset == nil) height toggle should only dirty dialog without error
        menu_ui.typeset = nil
        state.dirty_calls = {}
        reflow_menu.menu_items.header_toggle.callback(menu_inst)
        check(#set_margin_events == 5 and #state.dirty_calls == 1,
            "fixed-layout header toggle dirties dialog without emitting SetPageMargins")

        -- Progress-bar-only and empty header configurations
        mocks.reset({
            scale_factor = 2,
            initial_settings = {
                custom_header = {
                    enabled = true,
                    items = { "spacer" },
                    header_top_margin = 3,
                    header_bottom_margin = 2,
                    show_progress_bar = true,
                    progress_bar_height = 5,
                },
            },
        })
        mocks.loadPatch("2-reader-header.lua")
        local pb_only_doc = require("document/credocument"):new{}
        pb_only_doc:setPageMargins(10, 20, 10, 20)
        check(pb_only_doc:getPageMargins().top == 20 + 3 + 2 + 10,
            "progress-bar-only header reserves exact top/bottom margins + scaled bar height")

        mocks.reset({
            scale_factor = 2,
            initial_settings = {
                custom_header = {
                    enabled = true,
                    items = { "spacer" },
                    show_progress_bar = false,
                },
            },
        })
        mocks.loadPatch("2-reader-header.lua")
        local empty_doc = require("document/credocument"):new{}
        empty_doc:setPageMargins(10, 20, 10, 20)
        check(empty_doc:getPageMargins().top == 20,
            "empty header (spacer only, no progress bar) reserves 0 top margin")

        -- Frontlight toggle refreshes narrow header strip when only time is shown
        local state_time = mocks.reset({
            initial_settings = {
                custom_header = {
                    enabled = true,
                    items = { "time", "battery", "spacer", "percentage" },
                },
            },
        })
        mocks.loadPatch("2-reader-header.lua")
        local view_time = require("apps/reader/modules/readerview"):new{
            state = { page = 1 },
            dialog = {},
        }
        view_time:paintTo(nil, 0, 0)
        state_time.dirty_calls = {}
        view_time:onFrontlightStateChanged()
        check(#state_time.dirty_calls == 1
            and state_time.dirty_calls[1].region ~= nil
            and state_time.dirty_calls[1].region.h == view_time._header_cache.last_h,
            "frontlight toggle dirties header strip when time is enabled without frontlight/warmth")

        -- Frontlight toggle skips repaint when frontlight, warmth, and time are all absent
        local state_none = mocks.reset({
            initial_settings = {
                custom_header = {
                    enabled = true,
                    items = { "title", "spacer", "percentage" },
                },
            },
        })
        mocks.loadPatch("2-reader-header.lua")
        local view_none = require("apps/reader/modules/readerview"):new{
            state = { page = 1 },
            dialog = {},
        }
        view_none:paintTo(nil, 0, 0)
        state_none.dirty_calls = {}
        view_none:onFrontlightStateChanged()
        check(#state_none.dirty_calls == 0,
            "frontlight toggle skips setDirty when frontlight, warmth, and time are absent")

        -- Scroll mode, last-chapter pages_left, frontmatter chapter_progress, screen_pages time-to-read,
        -- ReaderToc chapter markers, overlay guard, onResume/onNetworkConnected, single-pass TextWidget, menu flags
        local state_edge = mocks.reset({
            initial_settings = {
                custom_header = {
                    enabled = true,
                    items = { "page_progress", "pages_left", "chapter_progress", "chapter_time_to_read", "spacer", "wifi" },
                    show_progress_bar = true,
                    progress_bar_mode = "book",
                    chapter_markers = "main",
                },
            },
        })
        mocks.loadPatch("2-reader-header.lua")
        local EdgeView = require("apps/reader/modules/readerview")
        local EdgeMenu = require("apps/reader/modules/readermenu")
        local saw_screen_pages = nil
        local toc_entries = { { depth = 1, page = 10 }, { depth = 2, page = 25 }, { depth = 1, page = 60 } }
        local edge_view = EdgeView:new{
            state = {}, -- scroll mode: state.page is nil
            dialog = {},
            ui = {
                document = {
                    getPageCount = function() return 100 end,
                    getTotalPagesLeft = function(_, p) return 100 - p end,
                },
                toc = {
                    toc = nil,
                    fillToc = function(self)
                        state_edge.counts.get_toc = state_edge.counts.get_toc + 1
                        self.toc = toc_entries
                    end,
                    getChapterPagesLeft = function(_, p, screen_pages)
                        if screen_pages ~= nil then
                            saw_screen_pages = screen_pages
                            return 8
                        end
                        return nil -- last chapter / TOC-less book
                    end,
                    getChapterPagesDone = function() return nil end, -- frontmatter before first TOC entry
                    getChapterPageCount = function() return 10 end,
                },
                statistics = {
                    getTimeForPages = function(_, n) return n .. "m" end,
                },
                view = {
                    footer = { pageno = 4, pages = 100, percent_finished = 0.04 },
                },
            },
        }
        edge_view.ui.dialog = edge_view.dialog

        edge_view:paintTo(nil, 0, 0)
        local left_txt = state_edge.painted_texts[1].text
        check(left_txt:find("4\u{00A0}/\u{00A0}100", 1, true) ~= nil,
            "scroll mode uses footer.pageno when state.page is nil: got " .. tostring(left_txt))
        check(left_txt:find("⇒\u{00A0}96", 1, true) ~= nil,
            "pages_left falls back to doc:getTotalPagesLeft when chapter pages left is nil: got " .. tostring(left_txt))
        check(left_txt:find("4\u{00A0}//\u{00A0}10", 1, true) ~= nil,
            "frontmatter chapter_progress uses pageno when getChapterPagesDone is nil: got " .. tostring(left_txt))
        check(saw_screen_pages == true and left_txt:find("⤻\u{00A0}8m", 1, true) ~= nil,
            "chapter_time_to_read passes screen_pages=true to getChapterPagesLeft")
        local edge_pb = state_edge.painted_pbs[1]
        check(state_edge.counts.get_toc == 1 and edge_pb.ticks and #edge_pb.ticks == 2
            and edge_pb.ticks[1] == 10 and edge_pb.ticks[2] == 60,
            "chapter markers populate from ui.toc:fillToc() and filter main chapters")

        -- Single-pass TextWidget allocation: changing footer.pageno allocates only 1 TextWidget (not 2)
        local text_new_before = state_edge.counts.text_new
        edge_view.ui.view.footer.pageno = 5
        edge_view:paintTo(nil, 0, 0)
        check(state_edge.counts.text_new == text_new_before + 1,
            "changing non-truncated header text allocates 1 TextWidget, got " .. tostring(state_edge.counts.text_new - text_new_before))
        check(state_edge.counts.get_toc == 1, "cached ReaderToc markers avoid re-calling fillToc on page turn")

        -- dirtyHeaderStrip overlay guard and onResume/onNetworkConnected hooks
        state_edge.dirty_calls = {}
        state_edge.topmost_widget = { covers_fullscreen = true }
        edge_view:onResume()
        edge_view:onNetworkConnected()
        check(#state_edge.dirty_calls == 0, "dirtyHeaderStrip skipped when topmost widget covers_fullscreen")
        state_edge.topmost_widget = { covers_header = true }
        edge_view:onNetworkDisconnected()
        check(#state_edge.dirty_calls == 0, "dirtyHeaderStrip skipped when topmost widget covers_header")
        state_edge.topmost_widget = nil
        edge_view:onResume()
        edge_view:onNetworkConnected()
        check(#state_edge.dirty_calls == 2, "onResume and onNetworkConnected dirty header strip when visible")

        -- Menu flags: Remove all fillers keep_menu_open, toggle items check_callback_updates_menu
        local edge_menu = EdgeMenu:new{ menu_items = {}, view = edge_view, ui = edge_view.ui }
        edge_menu:setUpdateItemTable()
        check(edge_menu.menu_items.header_toggle.check_callback_updates_menu == true,
            "header_toggle sets check_callback_updates_menu")
        local items_sub = edge_menu.menu_items.header_settings.sub_item_table[1].sub_item_table
        local filler_sub = items_sub[#items_sub].sub_item_table
        check(filler_sub[3].keep_menu_open == true, "Remove all fillers sets keep_menu_open = true")
        local time_sub = items_sub[1].sub_item_table
        check(time_sub[1].check_callback_updates_menu == true and time_sub[2].check_callback_updates_menu == true,
            "item toggle and hide-icon toggle set check_callback_updates_menu")
    end

    -- 4. 2-disable-sticky-keys.lua
    do
        local state = mocks.reset()
        local Device = require("device")
        mocks.loadPatch("2-disable-sticky-keys.lua")

        local ev1 = { type = 1, code = -25, value = 1 }
        Device.input:runAdjustHooks(ev1)
        check(ev1.value == 1, "first key press allowed")

        mocks.advanceTime(0.2)
        local ev2 = { type = 1, code = -25, value = 1 }
        Device.input:runAdjustHooks(ev2)
        check(ev2.value == -1, "sticky duplicate press within 500ms suppressed")

        local ev2_rep = { type = 1, code = -25, value = 2 }
        Device.input:runAdjustHooks(ev2_rep)
        check(ev2_rep.value == -1, "paired repeat of suppressed press suppressed")

        local ev2_rel = { type = 1, code = -25, value = 0 }
        Device.input:runAdjustHooks(ev2_rel)
        check(ev2_rel.value == -1, "paired release of suppressed press suppressed")

        mocks.advanceTime(0.6)
        local ev3 = { type = 1, code = -25, value = 1 }
        Device.input:runAdjustHooks(ev3)
        check(ev3.value == 1, "press after >500ms allowed")

        local touch1 = { type = 1, code = 0x14a, value = 1 }
        local touch2 = { type = 1, code = 0x14a, value = 1 }
        Device.input:runAdjustHooks(touch1)
        Device.input:runAdjustHooks(touch2)
        check(touch2.value == 1, "unmapped BTN_TOUCH never suppressed")

        -- SleepCover and Power are never debounced
        for _, special_code in ipairs({ 35, 116 }) do
            local s1 = { type = 1, code = special_code, value = 1 }
            local s2 = { type = 1, code = special_code, value = 1 }
            Device.input:runAdjustHooks(s1)
            Device.input:runAdjustHooks(s2)
            check(s2.value == 1, "SleepCover/Power key never suppressed: " .. special_code)
        end

        -- Pressing key B while key A is suppressed still drops key A's release
        mocks.advanceTime(0.6)
        local ka1 = { type = 1, code = -25, value = 1 }
        local ka2 = { type = 1, code = -25, value = 1 }
        local kb1 = { type = 1, code = -24, value = 1 }
        local ka2_rel = { type = 1, code = -25, value = 0 }
        Device.input:runAdjustHooks(ka1)
        mocks.advanceTime(0.1)
        Device.input:runAdjustHooks(ka2)
        Device.input:runAdjustHooks(kb1)
        Device.input:runAdjustHooks(ka2_rel)
        check(ka2.value == -1 and kb1.value == 1 and ka2_rel.value == -1,
            "pressing key B while key A is suppressed still drops key A's release")
    end

    -- 5. 2-open-url.lua
    do
        local state = mocks.reset()
        local ReaderHighlight = require("apps/reader/modules/readerhighlight")
        mocks.loadPatch("2-open-url.lua")

        local hl = {
            _highlight_buttons = {},
            onClose = function() end,
        }
        function hl:addToHighlightDialog(k, fn) self._highlight_buttons[k] = fn end
        ReaderHighlight.init(hl)

        local btn_fn = hl._highlight_buttons["08_open_url"]
        check(btn_fn ~= nil, "08_open_url button registered")

        -- Nil selected_text safe
        hl.selected_text = nil
        btn_fn(hl).callback()
        check(#state.opened_links == 0, "nil selected_text does not crash or open link")

        -- Bare domain + soft hyphen + whitespace + trailing punctuation
        hl.selected_text = { text = "  example.com/\u{00AD}some\npath.,; " }
        btn_fn(hl).callback()
        check(state.opened_links[1] == "https://example.com/somepath", "bare domain cleaned and https:// prepended")

        -- Existing scheme preserved
        hl.selected_text = { text = "http://koreader.rocks/docs" }
        btn_fn(hl).callback()
        check(state.opened_links[2] == "http://koreader.rocks/docs", "existing http:// scheme preserved")
    end

    -- 6. 2-auto-save-font-size.lua
    do
        local state = mocks.reset()
        local ReaderFont = require("apps/reader/modules/readerfont")
        mocks.loadPatch("2-auto-save-font-size.lua")

        local book1 = { configurable = { font_size = 18 } }
        ReaderFont.onReadSettings(book1, {})
        check(book1.configurable.font_size == 18 and book1._applied_font_size == 18,
            "keeps book font size when no global copt_font_size is saved")

        local rf = { configurable = { font_size = 20 } }
        ReaderFont.onSetFontSize(rf, 24)
        check(G_reader_settings:readSetting("copt_font_size") == 24 and state.counts.save_setting == 1,
            "saves updated font size")

        local book2 = { configurable = { font_size = 18 } }
        ReaderFont.onReadSettings(book2, {})
        check(book2.configurable.font_size == 24 and book2._applied_font_size == 24,
            "overrides book font size with global copt_font_size before original onReadSettings")
    end

    -- 7. 2-reload-book-on-hyphen-change.lua
    do
        local state = mocks.reset()
        local ReaderUserHyph = require("apps/reader/modules/readeruserhyph")
        mocks.loadPatch("2-reload-book-on-hyphen-change.lua")

        local events = {}
        local render_calls = 0
        local inst = {
            isAvailable = ReaderUserHyph.isAvailable,
            getDictionaryPath = ReaderUserHyph.getDictionaryPath,
            loadDictionary = ReaderUserHyph.loadDictionary,
            ui = {
                document = {
                    _document = {
                        requestRender = function() render_calls = render_calls + 1 end,
                    },
                },
                handleEvent = function(_, ev) table.insert(events, ev) end,
            },
        }
        ReaderUserHyph.loadUserDictionary(inst, 1)
        check(inst._last_load.force == true and render_calls == 1 and events[1].name == "UpdatePos",
            "reload=true calls requestRender and emits UpdatePos")
        ReaderUserHyph.loadUserDictionary(inst, nil)
        check(inst._last_load.force == false and render_calls == 2 and events[2].name == "UpdatePos",
            "reload=nil (menu toggle) also calls requestRender and emits UpdatePos")
    end

    local function hasExecCall(state, needle, exact)
        for _, cmd in ipairs(state.exec_calls) do
            if exact and cmd == needle or not exact and cmd:find(needle, 1, true) then
                return true
            end
        end
        return false
    end

    -- 9. 2-pb-send-to-pocketbook.lua
    do
        local function hasInkviewCall(state, fn, v)
            for _, call in ipairs(state.inkview_calls) do
                if call.fn == fn and (v == nil or call.v == v) then
                    return true
                end
            end
            return false
        end

        local function setupPatch(opts)
            local state = mocks.reset(opts)
            mocks.loadPatch("2-pb-send-to-pocketbook.lua")
            local fm_menu = require("apps/filemanager/filemanagermenu"):new{ menu_items = {} }
            local reader_menu = require("apps/reader/modules/readermenu"):new{ menu_items = {} }
            fm_menu:setUpdateItemTable()
            reader_menu:setUpdateItemTable()
            return state, fm_menu, reader_menu
        end

        -- 9a. Non-PocketBook device exits early without hooking menus
        do
            local state = mocks.reset({ is_pocketbook = false })
            mocks.loadPatch("2-pb-send-to-pocketbook.lua")
            local fm_menu = require("apps/filemanager/filemanagermenu"):new{ menu_items = {} }
            fm_menu:setUpdateItemTable()
            check(fm_menu.menu_items.pb_send_to_pocketbook_sync == nil, "non-PocketBook device skips menu item")
            check(state.dispatcher_actions.pb_send_to_pocketbook_sync == nil, "non-PocketBook device skips Dispatcher action")
        end

        -- 9b. Menu placement, idempotency, and lazy Dispatcher registration
        do
            local state, fm_menu, reader_menu = setupPatch({ wifi_on = false })
            local fm_order = require("ui/elements/filemanager_menu_order")
            local reader_order = require("ui/elements/reader_menu_order")
            check(state.dispatcher_actions.pb_send_to_pocketbook_sync ~= nil
                and state.dispatcher_actions.pb_send_to_pocketbook_sync.event == "PBSendToPocketBookSync",
                "Dispatcher action registered on menu init")

            state.dispatcher_actions = {}
            reader_menu:onDispatcherRegisterActions()
            check(state.dispatcher_actions.pb_send_to_pocketbook_sync ~= nil, "onDispatcherRegisterActions registers action")

            fm_menu:setUpdateItemTable()
            reader_menu:setUpdateItemTable()
            check(fm_order.tools[1] == "pb_send_to_pocketbook_sync" and fm_order.tools[2] == "----------------------------" and #fm_order.tools == 3,
                "FileManager tools order inserts once before separator")
            check(reader_order.tools[1] == "pb_send_to_pocketbook_sync" and reader_order.tools[2] == "----------------------------" and #reader_order.tools == 3,
                "Reader tools order inserts once before separator")
            check(fm_menu.menu_items.pb_send_to_pocketbook_sync ~= nil and reader_menu.menu_items.pb_send_to_pocketbook_sync ~= nil,
                "menu item populated on both menus")
        end

        -- 9c. Happy path when Wi-Fi off + tickAfterNext deferral + standby hold on 2s toast
        do
            local state, _, reader_menu = setupPatch({ wifi_on = false, wifi_connected = false })

            local fm_refreshes = 0
            require("apps/filemanager/filemanager").instance = {
                onRefresh = function() fm_refreshes = fm_refreshes + 1 end,
            }

            check(reader_menu:onPBSendToPocketBookSync() == true, "Dispatcher event handler returns true")
            check(#state.shown_widgets == 1 and state.shown_widgets[1].text == "Syncing Send-to-PocketBook…"
                and state.counts.force_repaint == 0 and #state.exec_calls == 0,
                "shows syncing banner and defers sync via tickAfterNext without forceRePaint")

            mocks.advanceTime(0)
            check(hasInkviewCall(state, "WiFiPower", 1)
                and hasExecCall(state, "/ebrmain/bin/netagent net on </dev/null >/dev/null 2>&1 &", true)
                and #state.sleep_durations == 1 and state.sleep_durations[1] == 1
                and hasInkviewCall(state, "NetConnect"),
                "powers radio, starts netagent net on detached, sleeps 1s, and connects")
            check(hasExecCall(state, "/ebrmain/bin/send_to_pb.app", true), "executes send_to_pb.app")
            check(hasExecCall(state, "/ebrmain/bin/netagent net off >/dev/null 2>&1", true)
                and hasInkviewCall(state, "WiFiPower", 0)
                and state.wifi_disable_calls == 0
                and not hasInkviewCall(state, "NetDisconnect")
                and not hasExecCall(state, "netagent wifi off"),
                "runs synchronous netagent net off and WiFiPower(0) without NetDisconnect or netagent wifi off")
            check(state.wifi_on == false and state.wifi_connected == false, "Wi-Fi off after sync")
            check(#state.closed_widgets == 1, "closes status banner")
            check(fm_refreshes == 1, "refreshes active FileManager on sync success")

            local toast = state.shown_widgets[#state.shown_widgets]
            check(toast.timeout == 2 and toast.text == "Send-to-PocketBook sync succeeded",
                "shows 2s success toast")
            check(state.standby_prevent_count == 0 and #state.tasks == 1,
                "schedules toast timeout without holding standby directly")

            mocks.advanceTime(2.0)
            check(#state.closed_widgets == 2 and state.standby_prevent_count == 0 and #state.tasks == 0,
                "closes toast after 2s timeout")
        end

        -- 9d. Already-connected Wi-Fi skips net on, unschedules keepWifiAlive, stubs turnOffWifi, and restores it
        do
            local state, fm_menu = setupPatch({ wifi_on = true, wifi_connected = true })
            local NetworkMgr = require("ui/network/manager")
            local orig_turn_off = NetworkMgr.turnOffWifi
            NetworkMgr:turnOnWifi()
            state.inkview_calls = {}
            check(#state.tasks == 1, "keepWifiAlive active before sync")

            local refreshes = 0
            require("apps/filemanager/filemanager").instance = {
                onRefresh = function() refreshes = refreshes + 1 end,
            }

            fm_menu.menu_items.pb_send_to_pocketbook_sync.callback()
            mocks.advanceTime(0)
            check(not hasExecCall(state, "netagent net on") and #state.sleep_durations == 0
                and not hasInkviewCall(state, "NetConnect"),
                "skips netagent net on, sleep, and NetConnect when already connected")
            check(hasExecCall(state, "/ebrmain/bin/netagent net off >/dev/null 2>&1", true)
                and hasInkviewCall(state, "WiFiPower", 0)
                and state.wifi_disable_calls == 1
                and not hasInkviewCall(state, "NetDisconnect")
                and not hasExecCall(state, "netagent wifi off")
                and NetworkMgr.turnOffWifi == orig_turn_off,
                "runs netagent net off and WiFiPower(0), syncs NetworkMgr without NetDisconnect, and restores turnOffWifi")
            check(#state.tasks == 1 and state.tasks[1].sec == 2 and state.standby_prevent_count == 0,
                "unschedules keepWifiAlive and keeps only toast timeout")
            check(refreshes == 1, "refreshes active FileManager after sync")

            local UIManager = require("ui/uimanager")
            local toast = state.shown_widgets[#state.shown_widgets]
            UIManager:close(toast)
            check(#state.tasks == 0 and state.standby_prevent_count == 0,
                "early toast close unschedules timeout cleanly")

            mocks.advanceTime(2.0)
            check(state.standby_prevent_count == 0 and #state.tasks == 0,
                "timeout does not fire after early close")
        end

        -- 9e. NetConnect failure, send_to_pb.app failure, and disableWifi error restore turnOffWifi cleanly
        do
            local state, fm_menu = setupPatch({ wifi_on = false, net_connect_ret = -11 })
            local refreshes = 0
            require("apps/filemanager/filemanager").instance = {
                onRefresh = function() refreshes = refreshes + 1 end,
            }

            fm_menu.menu_items.pb_send_to_pocketbook_sync.callback()
            mocks.advanceTime(0)
            check(not hasExecCall(state, "send_to_pb.app"), "skips send_to_pb.app on NetConnect failure")
            check(hasExecCall(state, "/ebrmain/bin/netagent net off >/dev/null 2>&1", true)
                and hasInkviewCall(state, "WiFiPower", 0)
                and not hasInkviewCall(state, "NetDisconnect")
                and not hasExecCall(state, "netagent wifi off"),
                "runs netagent net off and WiFiPower(0) after NetConnect failure without NetDisconnect or netagent wifi off")
            check(refreshes == 0 and state.shown_widgets[#state.shown_widgets].text == "Failed to connect to Wi-Fi"
                and state.standby_prevent_count == 0,
                "shows Wi-Fi failure toast and skips FileManager refresh")
            mocks.advanceTime(2.0)
            check(state.standby_prevent_count == 0 and #state.tasks == 0,
                "closes Wi-Fi failure toast after timeout")

            local state_err, fm_err = setupPatch({ wifi_on = true, wifi_connected = true })
            local err_refreshes = 0
            require("apps/filemanager/filemanager").instance = {
                onRefresh = function() err_refreshes = err_refreshes + 1 end,
            }
            state_err.exec_handler = function(cmd)
                return cmd:find("send_to_pb.app", 1, true) and 256 or 0
            end

            fm_err.menu_items.pb_send_to_pocketbook_sync.callback()
            mocks.advanceTime(0)
            check(err_refreshes == 0
                and hasExecCall(state_err, "/ebrmain/bin/netagent net off >/dev/null 2>&1", true)
                and hasInkviewCall(state_err, "WiFiPower", 0)
                and not hasInkviewCall(state_err, "NetDisconnect")
                and not hasExecCall(state_err, "netagent wifi off")
                and state_err.shown_widgets[#state_err.shown_widgets].text == "Send-to-PocketBook sync failed"
                and state_err.standby_prevent_count == 0,
                "shows sync failure toast and runs netagent net off and WiFiPower(0) on non-zero exit")
            mocks.advanceTime(2.0)
            check(state_err.standby_prevent_count == 0 and #state_err.tasks == 0,
                "closes sync failure toast after timeout")

            local state_throw, fm_throw = setupPatch({ wifi_on = true, wifi_connected = true })
            local nm_throw = require("ui/network/manager")
            local orig_turn_off = nm_throw.turnOffWifi
            nm_throw.disableWifi = function() error("boom") end
            fm_throw.menu_items.pb_send_to_pocketbook_sync.callback()
            local status_msg = state_throw.shown_widgets[1]
            local ok_throw = pcall(mocks.advanceTime, 0)
            check(not ok_throw and nm_throw.turnOffWifi == orig_turn_off
                and status_msg ~= nil and state_throw.closed_widgets[1] == status_msg,
                "restores NetworkMgr.turnOffWifi and closes status_msg even if disableWifi raises")
        end

        -- 9f. DNS-first readiness polling, missing/commented resolv.conf, route timeout, and teardown on error
        do
            -- Delayed DNS + delayed route: must NOT call isConnected() while DNS is absent
            local state_delay, fm_delay = setupPatch({
                wifi_on = false,
                wifi_connected = false,
                resolv_conf = function(n)
                    return n >= 3 and "nameserver 1.1.1.1\n" or false
                end,
                route_ready_after = 3,
            })
            fm_delay.menu_items.pb_send_to_pocketbook_sync.callback()
            mocks.advanceTime(0)
            check(state_delay.resolv_conf_reads == 4
                and state_delay.is_connected_calls == 3
                and #state_delay.sleep_durations == 4
                and state_delay.sleep_durations[1] == 1
                and state_delay.sleep_durations[2] == 0.2
                and state_delay.sleep_durations[3] == 0.2
                and state_delay.sleep_durations[4] == 0.2,
                "waits for active nameserver before calling isConnected() and polls route at 0.2s")
            check(hasExecCall(state_delay, "/ebrmain/bin/send_to_pb.app", true)
                and state_delay.shown_widgets[#state_delay.shown_widgets].text == "Send-to-PocketBook sync succeeded",
                "runs send_to_pb.app once DNS and route are ready")

            -- Missing /etc/resolv.conf times out cleanly without calling isConnected() after NetConnect
            local state_missing, fm_missing = setupPatch({
                wifi_on = false,
                wifi_connected = false,
                resolv_conf = false,
            })
            fm_missing.menu_items.pb_send_to_pocketbook_sync.callback()
            mocks.advanceTime(0)
            check(state_missing.is_connected_calls == 1
                and #state_missing.sleep_durations == 26
                and not hasExecCall(state_missing, "send_to_pb.app")
                and hasExecCall(state_missing, "/ebrmain/bin/netagent net off >/dev/null 2>&1", true)
                and hasInkviewCall(state_missing, "WiFiPower", 0)
                and state_missing.shown_widgets[#state_missing.shown_widgets].text == "Failed to connect to Wi-Fi",
                "missing /etc/resolv.conf does not latch isConnected(), skips sync, and powers off Wi-Fi")

            -- Commented and malformed nameserver lines are rejected
            local state_cmt, fm_cmt = setupPatch({
                wifi_on = false,
                wifi_connected = false,
                resolv_conf = "# nameserver 1.1.1.1\n; nameserver 8.8.8.8\nnameserver\n9.9.9.9\n",
            })
            fm_cmt.menu_items.pb_send_to_pocketbook_sync.callback()
            mocks.advanceTime(0)
            check(state_cmt.is_connected_calls == 1
                and #state_cmt.sleep_durations == 26
                and not hasExecCall(state_cmt, "send_to_pb.app")
                and state_cmt.shown_widgets[#state_cmt.shown_widgets].text == "Failed to connect to Wi-Fi",
                "ignores commented and malformed nameserver lines in /etc/resolv.conf")

            -- Valid DNS but route never comes up times out and tears down Wi-Fi
            local state_to, fm_to = setupPatch({
                wifi_on = false,
                wifi_connected = false,
                resolv_conf = "nameserver 1.1.1.1\n",
                route_ready_after = 999,
            })
            fm_to.menu_items.pb_send_to_pocketbook_sync.callback()
            mocks.advanceTime(0)
            check(#state_to.sleep_durations == 26
                and not hasExecCall(state_to, "send_to_pb.app")
                and hasExecCall(state_to, "/ebrmain/bin/netagent net off >/dev/null 2>&1", true)
                and hasInkviewCall(state_to, "WiFiPower", 0)
                and state_to.shown_widgets[#state_to.shown_widgets].text == "Failed to connect to Wi-Fi",
                "skips send_to_pb.app, powers off Wi-Fi, and reports Wi-Fi failure on route timeout")

            -- Unexpected error after WiFiPower(1) still tears down Wi-Fi and closes status banner
            local state_err, fm_err = setupPatch({ wifi_on = false, wifi_connected = false })
            require("ffi/inkview").NetConnect = function() error("netconnect boom") end
            fm_err.menu_items.pb_send_to_pocketbook_sync.callback()
            mocks.advanceTime(0)
            check(hasExecCall(state_err, "/ebrmain/bin/netagent net off >/dev/null 2>&1", true)
                and hasInkviewCall(state_err, "WiFiPower", 0)
                and #state_err.closed_widgets == 1
                and state_err.shown_widgets[#state_err.shown_widgets].text == "Failed to connect to Wi-Fi",
                "unexpected error after WiFiPower(1) still powers off Wi-Fi and closes status banner")
        end
    end

    -- 10. 2-fb2-to-epub.lua
    do
        local function setupPatch(opts)
            opts = opts or {}
            local files = {}
            if opts.has_bin ~= false then
                files["./bin/fbc"] = "file"
            end
            if opts.has_cfg then
                files["./bin/fbc.yaml"] = "file"
            end
            if opts.files then
                for k, v in pairs(opts.files) do
                    files[k] = v
                end
            end
            local state = mocks.reset({ data_dir = opts.data_dir, files = files })
            mocks.loadPatch("2-fb2-to-epub.lua")
            local FileManager = require("apps/filemanager/filemanager")
            local refreshes = 0
            local file_dialog = { _is_file_dialog = true }
            FileManager.instance = {
                file_chooser = { file_dialog = file_dialog },
                onRefresh = function()
                    refreshes = refreshes + 1
                end,
            }
            local row_func = FileManager.file_dialog_added_buttons[1]
            return state, FileManager, row_func, file_dialog, function() return refreshes end
        end

        -- 10a. Button visibility and extension mapping (.fb2 / .fb2.zip, case-insensitive)
        do
            local _, FileManager, row_func = setupPatch()
            check(#FileManager.file_dialog_added_buttons == 1
                and FileManager.file_dialog_added_buttons.index.fb2_to_epub == 1,
                "registers fb2_to_epub row on FileManager")
            check(row_func("/books/novel.fb2", false) == nil, "hides button for directories even with .fb2 name")
            check(row_func("/books/novel.epub", true) == nil, "hides button for .epub files")
            check(row_func("/books/archive.zip", true) == nil, "hides button for plain .zip files")
            for _, src in ipairs({ "/books/a.fb2", "/books/b.FB2", "/books/c.fb2.zip", "/books/d.FB2.ZIP" }) do
                local row = row_func(src, true)
                check(row ~= nil and #row == 1 and row[1].text == "Convert to EPUB",
                    "shows Convert to EPUB button for " .. src)
            end
        end

        -- 10b. Missing fbc binary logs to crash.log and shows clear path toast
        do
            local state, _, row_func, file_dialog, getRefreshes = setupPatch({ has_bin = false })
            local row = row_func("/books/test.fb2", true)
            row[1].callback()
            check(#state.closed_widgets == 1 and state.closed_widgets[1] == file_dialog,
                "closes file_dialog before missing-binary error")
            check(#state.exec_calls == 0 and #state.shown_widgets == 1
                and state.shown_widgets[1].text:find("./bin/fbc", 1, true) ~= nil
                and #state.logs == 1 and state.logs[1].level == "err"
                and state.logs[1].msg:find("./bin/fbc", 1, true) ~= nil
                and state.standby_prevent_count == 0 and getRefreshes() == 0,
                "logs missing binary, shows path toast without holding standby, and skips execution")
            mocks.advanceTime(2.0)
            check(state.standby_prevent_count == 0 and #state.tasks == 0,
                "closes missing-binary toast after timeout")
        end

        -- 10c. .fb2 conversion with fbc.yaml, POSIX apostrophe/Cyrillic quoting, and tickAfterNext
        do
            local state, _, row_func, file_dialog, getRefreshes = setupPatch({ has_cfg = true })
            local src = "/mnt/ext1/Книга 'Тест' 1.fb2"
            local out = "/mnt/ext1/Книга 'Тест' 1.epub"
            state.exec_handler = function()
                state.files[out] = "file"
                return 0
            end

            row_func(src, true)[1].callback()
            check(#state.closed_widgets == 1 and state.closed_widgets[1] == file_dialog,
                "closes file_dialog on tap")
            check(#state.shown_widgets == 1 and state.shown_widgets[1].text == "Converting to EPUB…"
                and #state.exec_calls == 0,
                "paints status banner before blocking conversion")

            mocks.advanceTime(0)
            local expected_cmd = "'./bin/fbc' -c './bin/fbc.yaml' convert --to epub3 --overwrite -o '/mnt/ext1/Книга '\\''Тест'\\'' 1.epub' '/mnt/ext1/Книга '\\''Тест'\\'' 1.fb2' >/dev/null"
            check(#state.exec_calls == 1 and hasExecCall(state, expected_cmd, true) and #state.logs == 0,
                "runs quoted command with -c fbc.yaml, --overwrite, and stderr left open")
            check(#state.closed_widgets == 2 and getRefreshes() == 1
                and state.shown_widgets[#state.shown_widgets].text == "Converted to EPUB"
                and state.standby_prevent_count == 0,
                "closes banner, refreshes FileManager, and shows 2s success toast without holding standby")

            mocks.advanceTime(2.0)
            check(#state.closed_widgets == 3 and state.standby_prevent_count == 0 and #state.tasks == 0,
                "closes success toast after 2s")
        end

        -- 10d. .fb2.zip without fbc.yaml omits -c and early toast close cleans up timer
        do
            local state, _, row_func, _, getRefreshes = setupPatch({ has_cfg = false })
            local src = "/mnt/ext1/Books/Роман.fb2.zip"
            local out = "/mnt/ext1/Books/Роман.epub"
            state.exec_handler = function()
                state.files[out] = "file"
                return 0
            end

            row_func(src, true)[1].callback()
            mocks.advanceTime(0)
            local expected_cmd = "'./bin/fbc' convert --to epub3 --overwrite -o '/mnt/ext1/Books/Роман.epub' '/mnt/ext1/Books/Роман.fb2.zip' >/dev/null"
            check(#state.exec_calls == 1 and hasExecCall(state, expected_cmd, true) and getRefreshes() == 1,
                "strips .fb2.zip to .epub and omits -c when fbc.yaml is absent")

            local toast = state.shown_widgets[#state.shown_widgets]
            require("ui/uimanager"):close(toast)
            check(state.standby_prevent_count == 0 and #state.tasks == 0,
                "early toast close unschedules timeout cleanly")
            mocks.advanceTime(2.0)
            check(state.standby_prevent_count == 0 and #state.tasks == 0,
                "timeout does not fire after early close")
        end

        -- 10e. Existing .epub opens ConfirmBox; cancel skips, Overwrite runs conversion
        do
            local state, _, row_func, _, getRefreshes = setupPatch({
                has_cfg = true,
                files = { ["/mnt/ext1/book.epub"] = "file" },
            })
            row_func("/mnt/ext1/book.fb2", true)[1].callback()
            local cb = state.shown_widgets[#state.shown_widgets]
            check(cb._is_confirmbox == true and cb.ok_text == "Overwrite" and #state.exec_calls == 0 and #state.tasks == 0,
                "prompts with Overwrite ConfirmBox when destination .epub already exists")

            require("ui/uimanager"):close(cb)
            check(#state.exec_calls == 0 and getRefreshes() == 0, "cancelling ConfirmBox leaves file untouched")

            state.exec_handler = function() return 0 end
            cb.ok_callback()
            check(state.shown_widgets[#state.shown_widgets].text == "Converting to EPUB…",
                "confirming Overwrite shows converting banner")
            mocks.advanceTime(0)
            check(hasExecCall(state, "--overwrite") and getRefreshes() == 1
                and state.shown_widgets[#state.shown_widgets].text == "Converted to EPUB",
                "passes --overwrite and refreshes on confirmed overwrite")
            mocks.advanceTime(2.0)
            check(state.standby_prevent_count == 0 and #state.tasks == 0, "closes overwrite toast after timeout")
        end

        -- 10f. Non-zero exit or exit 0 with missing output file logs details to crash.log and skips refresh
        do
            for _, tc in ipairs({
                { name = "non-zero exit", handler = function() return 256 end },
                { name = "missing output file", handler = function() return 0 end },
            }) do
                local state, _, row_func, _, getRefreshes = setupPatch({ has_cfg = true })
                state.exec_handler = tc.handler
                row_func("/mnt/ext1/broken.fb2", true)[1].callback()
                mocks.advanceTime(0)
                check(getRefreshes() == 0
                    and #state.logs == 1 and state.logs[1].level == "err"
                    and state.logs[1].msg:find("fb2-to-epub: conversion failed:", 1, true) ~= nil
                    and state.logs[1].msg:find("ret=", 1, true) ~= nil
                    and state.logs[1].msg:find("out_exists=", 1, true) ~= nil
                    and state.shown_widgets[#state.shown_widgets].text == "EPUB conversion failed"
                    and state.standby_prevent_count == 0,
                    "logs conversion failure, shows error toast without refresh on " .. tc.name)
                mocks.advanceTime(2.0)
                check(state.standby_prevent_count == 0 and #state.tasks == 0,
                    "closes error toast after timeout on " .. tc.name)
            end
        end
    end

    -- 11. 2-pb-open-drm-native.lua
    do
        local function setupPatch(opts)
            opts = opts or {}
            local state = mocks.reset({
                is_pocketbook = opts.is_pocketbook,
                archives = opts.archives,
            })
            mocks.loadPatch("2-pb-open-drm-native.lua")
            local FileManager = require("apps/filemanager/filemanager")
            local ReaderUI = require("apps/reader/readerui")
            local filemanagerutil = require("apps/filemanager/filemanagerutil")
            local fm_inst = setmetatable({
                refreshes = 0,
                onRefresh = function(self)
                    self.refreshes = self.refreshes + 1
                    return true
                end,
            }, { __index = FileManager })
            if opts.has_fm ~= false then
                FileManager.instance = fm_inst
            end
            return state, FileManager, ReaderUI, filemanagerutil, fm_inst
        end

        local temp_idx = 0
        local function withTempPdf(bytes, fn)
            temp_idx = temp_idx + 1
            local path = string.format("/tmp/test_open_drm_%d.pdf", temp_idx)
            local f = assert(io.open(path, "wb"))
            f:write(bytes)
            f:close()
            local ok, err = pcall(fn, path)
            os.remove(path)
            if not ok then
                error(err, 0)
            end
        end

        local function checkOpenBook(call, expected_path, expected_params, expected_flags, label)
            check(call ~= nil and call.fn == "OpenBook"
                and call.path == expected_path
                and call.params == expected_params
                and call.flags == expected_flags, label)
        end

        -- 11a. Non-PocketBook guard leaves hooks untouched
        do
            mocks.reset({ is_pocketbook = false })
            local FileManager = require("apps/filemanager/filemanager")
            local ReaderUI = require("apps/reader/readerui")
            local filemanagerutil = require("apps/filemanager/filemanagerutil")
            local orig_openFile = filemanagerutil.openFile
            local orig_showReader = ReaderUI.showReader
            local orig_onResume = FileManager.onResume
            mocks.loadPatch("2-pb-open-drm-native.lua")
            check(filemanagerutil.openFile == orig_openFile
                and ReaderUI.showReader == orig_showReader
                and FileManager.onResume == orig_onResume,
                "non-PocketBook device exits early without wrapping hooks")
        end

        -- 11b. License files (.acsm/.lcpl/.lcpdf) launch OpenBook + selective onResume refresh
        do
            local state, _, _, filemanagerutil, fm_inst = setupPatch()
            state.files["/mnt/ext1/loan.acsm"] = "file"
            state.files["/mnt/ext1/loan.lcpl"] = "file"
            state.files["/mnt/ext1/book.lcpdf"] = "file"
            filemanagerutil.openFile(fm_inst, "/mnt/ext1/loan.acsm")
            check(#state.inkview_calls == 1 and #state.fm_open_calls == 0
                and state.counts.archiver_open == 0,
                ".acsm skips KOReader open and Archiver")
            checkOpenBook(state.inkview_calls[1], "/mnt/ext1/loan.acsm", nil, 3,
                ".acsm opens via OpenBook with OB_ADDTOLAST|OB_WITHRETURN")
            fm_inst:onResume()
            check(fm_inst.refreshes == 1, "onResume refreshes FileManager once after .acsm")
            fm_inst:onResume()
            check(fm_inst.refreshes == 1, "second onResume does not refresh again")

            filemanagerutil.openFile(fm_inst, "/mnt/ext1/loan.lcpl")
            check(#state.inkview_calls == 2, ".lcpl triggers second InkView launch")
            checkOpenBook(state.inkview_calls[2], "/mnt/ext1/loan.lcpl", nil, 3,
                ".lcpl opens via OpenBook")
            fm_inst:onResume()
            check(fm_inst.refreshes == 2, "onResume refreshes FileManager after .lcpl")

            filemanagerutil.openFile(fm_inst, "/mnt/ext1/book.lcpdf")
            check(#state.inkview_calls == 3, ".lcpdf triggers third InkView launch")
            checkOpenBook(state.inkview_calls[3], "/mnt/ext1/book.lcpdf", nil, 3,
                ".lcpdf opens via OpenBook")
            fm_inst:onResume()
            check(fm_inst.refreshes == 2, "onResume does not refresh after .lcpdf")

            -- Missing .acsm falls through to KOReader instead of calling OpenBook on a stale path
            filemanagerutil.openFile(fm_inst, "/mnt/ext1/deleted.acsm")
            check(#state.inkview_calls == 3 and #state.fm_open_calls == 1,
                "missing .acsm falls through to KOReader open")
        end

        -- 11c. EPUB DRM detection (rights.xml, license.lcpl vs font obfuscation & plain)
        do
            local epub_cases = {
                {
                    name = "Adobe ADEPT rights.xml",
                    path = "/books/case_1.epub",
                    drm = true,
                    entries = {
                        { path = "mimetype" },
                        { path = "META-INF/rights.xml" },
                    },
                },
                {
                    name = "Adobe ADEPT rights.xml with spaces",
                    path = "/mnt/ext1/Digital Editions/My Book.epub",
                    drm = true,
                    entries = {
                        { path = "META-INF/rights.xml" },
                    },
                },
                {
                    name = "Readium LCP license.lcpl",
                    path = "/books/case_3.epub",
                    drm = true,
                    entries = {
                        { path = "META-INF/license.lcpl" },
                    },
                },
                {
                    name = "Readium LCP license.lcpl on epub3",
                    path = "/books/case_4.epub3",
                    drm = true,
                    entries = {
                        { path = "META-INF/license.lcpl" },
                    },
                },
                {
                    name = "font obfuscation only (encryption.xml without rights/lcpl)",
                    path = "/books/case_5.epub",
                    drm = false,
                    entries = {
                        { path = "META-INF/encryption.xml" },
                        { path = "OEBPS/ch1.xhtml" },
                    },
                },
                {
                    name = "plain EPUB without DRM files",
                    path = "/books/case_6.epub",
                    drm = false,
                    entries = {
                        { path = "META-INF/container.xml" },
                        { path = "OEBPS/ch1.xhtml" },
                    },
                },
            }

            for _, tc in ipairs(epub_cases) do
                local state, _, _, filemanagerutil, fm_inst = setupPatch({
                    archives = { [tc.path] = tc.entries },
                })
                filemanagerutil.openFile(fm_inst, tc.path)
                if tc.drm then
                    check(#state.inkview_calls == 1 and #state.fm_open_calls == 0
                        and #state.reader_show_calls == 0,
                        tc.name .. " skips KOReader open")
                    checkOpenBook(state.inkview_calls[1], "/ebrmain/bin/eink-reader.app", tc.path, 3,
                        tc.name .. " launches eink-reader.app via OpenBook")
                else
                    check(#state.inkview_calls == 0 and #state.fm_open_calls == 1
                        and #state.reader_show_calls == 1,
                        tc.name .. " passes through to KOReader")
                end
                check(state.counts.archiver_open == 1 and state.counts.archiver_close == 1,
                    tc.name .. " scans archive once and closes cleanly")
            end

            -- Non-EPUB/PDF (.fb2) skips Archiver completely
            local state, _, _, filemanagerutil, fm_inst = setupPatch()
            filemanagerutil.openFile(fm_inst, "/books/war_and_peace.fb2")
            check(state.counts.archiver_open == 0 and #state.fm_open_calls == 1
                and #state.reader_show_calls == 1 and #state.inkview_calls == 0,
                ".fb2 passes through without invoking Archiver")
        end

        -- 11d. PDF DRM detection (>128 KiB head/tail splits, compact Filter, Standard vs ADEPT)
        do
            local pad = string.rep("0", 140000)
            local pdf_cases = {
                {
                    name = "ADEPT /EBX_HANDLER in tail",
                    drm = true,
                    bytes = "%PDF-1.6\n" .. pad .. "\ntrailer << /Encrypt 5 0 R >>\n5 0 obj << /Filter /EBX_HANDLER >>\n",
                },
                {
                    name = "Linearized ADEPT /EBX_HANDLER in head",
                    drm = true,
                    bytes = "%PDF-1.6\n/Encrypt 3 0 R /Filter /EBX_HANDLER\n" .. pad .. "\n%%EOF",
                },
                {
                    name = "Compact /Filter/EBX_HANDLER",
                    drm = true,
                    bytes = "%PDF-1.7\n<< /Encrypt 1 0 R /Filter/EBX_HANDLER >>\n%%EOF",
                },
                {
                    name = "Adobe PubSec",
                    drm = true,
                    bytes = "%PDF-1.7\n<< /Encrypt 2 0 R /Filter /Adobe.PubSec >>\n%%EOF",
                },
                {
                    name = "Adobe APS",
                    drm = true,
                    bytes = "%PDF-1.7\n<< /Encrypt 2 0 R /Filter /Adobe.APS >>\n%%EOF",
                },
                {
                    name = "User password /Standard PDF",
                    drm = false,
                    bytes = "%PDF-1.7\n<< /Encrypt 2 0 R /Filter /Standard /V 2 >>\n%%EOF",
                },
                {
                    name = "Plain PDF",
                    drm = false,
                    bytes = "%PDF-1.7\n1 0 obj << /Type /Catalog >> endobj\n%%EOF",
                },
            }

            for _, tc in ipairs(pdf_cases) do
                withTempPdf(tc.bytes, function(path)
                    local state, _, _, filemanagerutil, fm_inst = setupPatch()
                    filemanagerutil.openFile(fm_inst, path)
                    if tc.drm then
                        check(#state.inkview_calls == 1 and #state.fm_open_calls == 0
                            and #state.reader_show_calls == 0,
                            "PDF " .. tc.name .. " skips KOReader open")
                        checkOpenBook(state.inkview_calls[1], "/ebrmain/bin/eink-reader.app", path, 3,
                            "PDF " .. tc.name .. " opens via eink-reader.app OpenBook")
                    else
                        check(#state.inkview_calls == 0 and #state.fm_open_calls == 1
                            and #state.reader_show_calls == 1,
                            "PDF " .. tc.name .. " passes through to KOReader")
                    end
                end)
            end
        end

        -- 11e. ReaderUI overlay tap, forced Open-With passthrough, and cold-start flags
        do
            local drm_epub = "/books/library_loan.epub"
            local drm_entries = { { path = "META-INF/rights.xml" } }

            -- Reader overlay tap (ui.document ~= nil) runs caller_pre_callback and opens natively
            local state1, _, _, filemanagerutil = setupPatch({
                archives = { [drm_epub] = drm_entries },
            })
            local pre_called = false
            filemanagerutil.openFile({ document = {} }, drm_epub, function() pre_called = true end)
            check(pre_called and #state1.inkview_calls == 1 and #state1.fm_open_calls == 0,
                "ReaderUI overlay tap runs caller_pre_callback and skips KOReader open")
            checkOpenBook(state1.inkview_calls[1], "/ebrmain/bin/eink-reader.app", drm_epub, 3,
                "ReaderUI overlay tap opens DRM book via eink-reader.app OpenBook")

            -- Open With forced provider bypasses native redirect
            local state2, _, ReaderUI = setupPatch({
                archives = { [drm_epub] = drm_entries },
            })
            local fake_prov = { provider = "crengine" }
            ReaderUI:showReader(drm_epub, fake_prov, nil, true)
            check(#state2.inkview_calls == 0 and #state2.reader_show_calls == 1
                and state2.reader_show_calls[1].provider == fake_prov,
                "forced Open-With provider skips native redirect")

            -- Non-forced default provider (e.g., FileManager:openFile) still redirects DRM book
            ReaderUI:showReader(drm_epub, fake_prov, nil, nil)
            check(#state2.inkview_calls == 1 and #state2.reader_show_calls == 1,
                "non-forced default provider redirects DRM book to native reader")

            -- Reloading skips native redirect
            ReaderUI.reloading = true
            ReaderUI:showReader(drm_epub, fake_prov, nil, nil)
            ReaderUI.reloading = nil
            check(#state2.inkview_calls == 1 and #state2.reader_show_calls == 2,
                "self.reloading skips native redirect")

            -- Cold start (no FileManager.instance or ReaderUI.instance) uses OB_ADDTOLAST (1) only
            local state3, _, ReaderUI3 = setupPatch({
                has_fm = false,
                archives = { [drm_epub] = drm_entries },
            })
            ReaderUI3:showReader(drm_epub)
            check(#state3.inkview_calls == 1 and #state3.reader_show_calls == 0,
                "cold-start ReaderUI:showReader intercepts DRM book")
            checkOpenBook(state3.inkview_calls[1], "/ebrmain/bin/eink-reader.app", drm_epub, 1,
                "cold-start ReaderUI:showReader launches eink-reader.app OpenBook with OB_ADDTOLAST only")
        end
    end

    -- 12. 2-fm-unopened-filesize.lua
    do
        local function setupPatch(bookinfo_settings)
            local state = mocks.reset({ bookinfo_settings = bookinfo_settings or {} })
            mocks.loadPatch("2-fm-unopened-filesize.lua")
            mocks.triggerPluginPatch("coverbrowser")
            local ListMenu = require("listmenu")
            return state, ListMenu
        end

        local function renderEntry(ListMenu, entry)
            return ListMenu._updateItemsBuildUI({ entry = entry })
        end

        -- 12a. Unopened reflowable book sorted by date keeps line 1 and shows size on line 2
        do
            local _, ListMenu = setupPatch()
            local item = renderEntry(ListMenu, {
                is_file = true,
                path = "/books/novel.epub",
                attr = { size = 1500000 },
                mandatory = "2026-12-17",
                _pages_str = "",
            })
            check(item._wright_items[1].text == "epub  2026-12-17",
                "line 1 preserves filetype and date: got " .. tostring(item._wright_items[1].text))
            check(item._wright_items[2].text == "1.5 MB",
                "unopened reflowable book shows file size on line 2: got " .. tostring(item._wright_items[2].text))
            check(item._wright_width >= item._wright_items[2]:getSize().w,
                "right widget width covers line 2 size text")
        end

        -- 12b. Opened book keeps page progress on line 2
        do
            local _, ListMenu = setupPatch()
            local item = renderEntry(ListMenu, {
                is_file = true,
                path = "/books/reading.epub",
                attr = { size = 1500000 },
                mandatory = "2026-12-17",
                _pages_str = "Page 12 of 340",
            })
            check(item._wright_items[2].text == "Page 12 of 340",
                "opened book keeps page progress on line 2: got " .. tostring(item._wright_items[2].text))
        end

        -- 12c. Unopened PDF/DjVu keeps total pages on line 2
        do
            local _, ListMenu = setupPatch()
            local item = renderEntry(ListMenu, {
                is_file = true,
                path = "/books/manual.pdf",
                attr = { size = 4200000 },
                mandatory = "2026-12-17",
                _pages_str = "340 pages",
            })
            check(item._wright_items[2].text == "340 pages",
                "unopened PDF keeps page count on line 2: got " .. tostring(item._wright_items[2].text))
        end

        -- 12d. Sorted by name/size avoids duplicate size unless hide_file_info is set
        do
            local _, ListMenu = setupPatch({ hide_file_info = false })
            local plain = renderEntry(ListMenu, {
                is_file = true,
                path = "/books/a.epub",
                attr = { size = 1500000 },
                mandatory = "1.5 MB",
                _pages_str = "",
            })
            check(plain._wright_items[2].text == "",
                "no duplicate size when line 1 already ends with size")
            local starred = renderEntry(ListMenu, {
                is_file = true,
                path = "/books/b.epub",
                attr = { size = 1500000 },
                mandatory = "☆ 1.5 MB",
                _pages_str = "",
            })
            check(starred._wright_items[2].text == "",
                "no duplicate size when bookmarked line 1 already ends with size")

            local _, ListMenuHidden = setupPatch({ hide_file_info = true })
            local hidden = renderEntry(ListMenuHidden, {
                is_file = true,
                path = "/books/c.epub",
                attr = { size = 1500000 },
                mandatory = "1.5 MB",
                _pages_str = "",
            })
            check(hidden._wright_items[1].text == "1.5 MB",
                "shows size on line 2 when hide_file_info hides line 1: got " .. tostring(hidden._wright_items[1].text))
        end

        -- 12e. Directories stay untouched
        do
            local _, ListMenu = setupPatch()
            local item = renderEntry(ListMenu, {
                path = "/books/SciFi",
                mandatory = "3 items",
            })
            check(item._wright_items[1].text == "3 items",
                "directory mandatory text stays untouched: got " .. tostring(item._wright_items[1].text))
        end

        -- 12f. Collection entry uses entry.file and formats kB
        do
            local _, ListMenu = setupPatch()
            local item = renderEntry(ListMenu, {
                file = "/books/a.epub",
                attr = { size = 820000 },
                mandatory = "2026-12-17",
                _pages_str = "",
            })
            check(item._wright_items[2].text == "820.0 kB",
                "collection entry shows friendly kB size: got " .. tostring(item._wright_items[2].text))
        end

        -- 12g. Idempotent patch callback and error cleanup of pending_size
        do
            local _, ListMenu = setupPatch()
            local userpatch = require("userpatch")
            local ListMenuItem = userpatch.getUpValue(ListMenu._updateItemsBuildUI, "ListMenuItem")
            local first_update = ListMenuItem.update
            mocks.triggerPluginPatch("coverbrowser")
            check(ListMenuItem.update == first_update,
                "re-running coverbrowser patch callback does not double-wrap ListMenuItem.update")

            local ok = pcall(renderEntry, ListMenu, {
                is_file = true,
                path = "/books/boom.epub",
                attr = { size = 999000 },
                mandatory = "2026-12-17",
                _pages_str = "",
                _fail_update = true,
            })
            check(not ok, "error in orig ListMenuItem.update propagates")

            -- Subsequent directory/empty-text call must not leak stale pending_size from failed call
            local after_err = renderEntry(ListMenu, {
                path = "/books/EmptyDir",
                mandatory = "",
            })
            check(after_err._wright_items[1].text == "",
                "pending_size is cleared even after ListMenuItem.update error: got " .. tostring(after_err._wright_items[1].text))
        end

        -- 12h. Skips unextracted bookinfo_found == false and consumes pending_size only once
        do
            local _, ListMenu = setupPatch()
            local not_found = renderEntry(ListMenu, {
                is_file = true,
                path = "/books/pending_scan.epub",
                attr = { size = 1500000 },
                mandatory = "2026-12-17",
                _pages_str = "",
                _bookinfo_not_found = true,
            })
            check(not_found._wright_items[2].text == "",
                "does not inject file size when bookinfo_found is false: got " .. tostring(not_found._wright_items[2].text))

            local empty_info = renderEntry(ListMenu, {
                is_file = true,
                path = "/books/empty_info.epub",
                attr = { size = 1500000 },
                mandatory = "2026-12-17",
                _pages_str = "",
                _empty_fileinfo = true,
            })
            check(empty_info._wright_items[1].text == "1.5 MB" and empty_info._wright_items[2].text == "",
                "consumes pending_size once without duplicating onto second empty TextWidget")
        end
    end

    -- 13. 2-pb-syslogger.lua
    do
        local function readAllFile(path)
            local f = io.open(path, "rb")
            if not f then
                return nil
            end
            local s = f:read("*a")
            f:close()
            return s
        end

        local function writeAllFile(path, content)
            local f = assert(io.open(path, "wb"))
            f:write(content)
            f:close()
        end

        local function findUpValue(fn, target_name)
            local i = 1
            while true do
                local name, val = debug.getupvalue(fn, i)
                if not name then
                    return nil, nil
                end
                if name == target_name then
                    return val, i
                end
                i = i + 1
            end
        end

        local function listBootLogs(dir)
            local res = {}
            local lfs = require("libs/libkoreader-lfs")
            for name in lfs.dir(dir) do
                if name:match("^boot%-.*%.log$") then
                    table.insert(res, name)
                end
            end
            table.sort(res)
            return res
        end

        local function loadSysloggerWithStubs(data_dir, boot_id_val, get_klog, opts)
            opts = opts or {}
            opts.data_dir = data_dir
            local state = mocks.reset(opts)
            mocks.loadPatch("2-pb-syslogger.lua")
            local Device = require("device")
            local UIManager = require("ui/uimanager")
            local powerd = Device:getPowerDevice()

            local flushLog = findUpValue(powerd.beforeSuspend, "flushLog")
            assert(flushLog, "expected flushLog upvalue on powerd.beforeSuspend")
            local ensureInit = findUpValue(flushLog, "ensureInit")
            assert(ensureInit, "expected ensureInit upvalue on flushLog")
            local _, klog_idx = findUpValue(flushLog, "readKernelLog")
            assert(klog_idx, "expected readKernelLog upvalue on flushLog")
            local _, boot_idx = findUpValue(ensureInit, "readBootId")
            assert(boot_idx, "expected readBootId upvalue on ensureInit")

            debug.setupvalue(flushLog, klog_idx, get_klog)
            debug.setupvalue(ensureInit, boot_idx, function() return boot_id_val end)
            return state, Device, UIManager, powerd
        end

        local tmp_dir = mocks.makeTempDir()
        local ok_all, err_all = pcall(function()
            local log_dir = tmp_dir .. "/syslogs"
            local current_log = log_dir .. "/current.log"

            -- 14a. Startup flush creates current.log with boot_id, health summary, dmesg, and fsyncs
            local klog_text = "<6>[    0.100000] boot start\n<6>[    1.200000] line one\n"
            local state, Device, UIManager, powerd = loadSysloggerWithStubs(tmp_dir, "boot-1", function() return klog_text end)
            mocks.advanceTime(0.01)
            local content = readAllFile(current_log)
            check(content ~= nil, "startup flush creates syslogs/current.log")
            check(content:match("^# boot_id=boot%-1\n") ~= nil, "current.log starts with boot_id header")
            check(content:match("%[START%] up=.* mem_avail=.* rss=.* bat=88%%") ~= nil, "START health summary includes stats")
            check(content:find("line one", 1, true) ~= nil, "START flush writes initial dmesg")
            check(state.counts.fsync_file == 1 and state.counts.fsync_dir == 1,
                "initial creation fsyncs both file and directory")

            -- 14b. waitEvent + CLOCK_BOOTTIME throttling works with frozen CLOCK_MONOTONIC
            klog_text = klog_text .. "<4>[   65.000000] line two\n"
            state.boot_offset_us = 30 * 1000000
            Device.input:waitEvent(0, 0)
            check(#state.tasks == 0, "waitEvent does not flush before 60s CLOCK_BOOTTIME elapsed")

            state.boot_offset_us = 61 * 1000000
            Device.input:waitEvent(0, 0)
            Device.input:waitEvent(0, 0)
            check(#state.tasks == 1, "rapid waitEvent calls schedule only one deferred tickAfterNext flush")
            mocks.advanceTime(0.01)
            content = readAllFile(current_log)
            local _, line_one_count = content:gsub("line one", "")
            check(line_one_count == 1, "TICK flush deduplicates previously written dmesg lines")
            check(content:match("%[TICK%]") ~= nil and content:find("line two", 1, true) ~= nil,
                "TICK flush appends newly added dmesg lines")
            check(#state.tasks == 0, "no persistent scheduleIn timer remains after TICK flush")

            -- 14c. Ring-buffer wrap emits RING_WRAPPED marker
            klog_text = "<3>[  200.000000] wrapped entry\n"
            state.boot_offset_us = state.boot_offset_us + 61 * 1000000
            Device.input:waitEvent(0, 0)
            mocks.advanceTime(0.01)
            content = readAllFile(current_log)
            check(content:find("# [RING_WRAPPED]", 1, true) ~= nil and content:find("wrapped entry", 1, true) ~= nil,
                "ring wrap writes RING_WRAPPED marker and new buffer")

            -- 14d. Lifecycle: beforeSuspend cancels pending flush and writes SUSPEND; afterResume writes RESUME
            state.boot_offset_us = state.boot_offset_us + 61 * 1000000
            Device.input:waitEvent(0, 0)
            check(#state.tasks == 1, "pending tickAfterNext task exists before suspend")
            klog_text = klog_text .. "<6>[  260.000000] before sleep\n"
            powerd:beforeSuspend()
            check(#state.tasks == 0, "beforeSuspend cancels pending tickAfterNext wrapper and callback")
            content = readAllFile(current_log)
            check(content:match("%[SUSPEND%]") ~= nil and content:find("before sleep", 1, true) ~= nil,
                "beforeSuspend flushes SUSPEND entry")

            klog_text = klog_text .. "<6>[  300.000000] after wake\n"
            powerd:afterResume()
            content = readAllFile(current_log)
            check(content:match("%[RESUME%]") ~= nil and content:find("after wake", 1, true) ~= nil,
                "afterResume flushes RESUME entry")

            -- 14e. Same-boot KOReader restart appends without duplicating existing lines
            state, Device, UIManager, powerd = loadSysloggerWithStubs(tmp_dir, "boot-1", function()
                return klog_text .. "<6>[  310.000000] after ko restart\n"
            end)
            mocks.advanceTime(0.01)
            content = readAllFile(current_log)
            local _, wake_count = content:gsub("after wake", "")
            check(wake_count == 1 and content:find("after ko restart", 1, true) ~= nil,
                "same-boot restart resumes tail anchor without duplicating lines")

            -- 14f. Reboot without [EXIT] rotates to -unclean.log
            state, Device, UIManager, powerd = loadSysloggerWithStubs(tmp_dir, "boot-2", function()
                return "<6>[    0.100000] second boot\n"
            end)
            mocks.advanceTime(0.01)
            local archives = listBootLogs(log_dir)
            check(#archives == 1 and archives[1]:match("%-unclean%.log$") ~= nil,
                "reboot without EXIT rotates previous log to -unclean.log")

            -- 14g. Clean quit writes [EXIT] once; next boot rotates without -unclean
            UIManager:quit()
            UIManager:quit()
            content = readAllFile(current_log)
            local _, exit_count = content:gsub("%[EXIT%]", "")
            check(exit_count == 1, "UIManager:quit flushes EXIT once even if called twice")

            -- Backdate existing current.log timestamp so archive filename differs from unclean archive
            writeAllFile(current_log, "# boot_id=boot-2\n# [2026-01-02 03:04:05] [EXIT] up=10s\n")
            state, Device, UIManager, powerd = loadSysloggerWithStubs(tmp_dir, "boot-3", function()
                return "<6>[    0.100000] third boot\n"
            end)
            mocks.advanceTime(0.01)
            archives = listBootLogs(log_dir)
            local found_clean = false
            for _, name in ipairs(archives) do
                if name == "boot-20260102-030405.log" then
                    found_clean = true
                end
            end
            check(found_clean, "reboot after EXIT rotates previous log to clean boot-<ts>.log")

            -- 14h. Pruning keeps only last 5 boot archives
            for idx = 1, 5 do
                writeAllFile(
                    log_dir .. string.format("/boot-2025010%d-000000.log", idx),
                    "old archive " .. idx .. "\n"
                )
            end
            writeAllFile(current_log, "# boot_id=boot-old\n# [2026-02-01 00:00:00] [EXIT] up=1s\n")
            loadSysloggerWithStubs(tmp_dir, "boot-4", function() return "<6>[0.1] fourth\n" end)
            mocks.advanceTime(0.01)
            archives = listBootLogs(log_dir)
            check(#archives == 5, "archive pruning keeps at most 5 previous boot logs, got " .. #archives)

            -- 14i. Rolling size cap trims >512 KiB log to ~384 KiB preserving boot_id and TRIMMED marker
            local big_line = "<6>[  500.000000] " .. string.rep("x", 100) .. "\n"
            local big_buf = string.rep(big_line, 4600)
            state, Device, UIManager, powerd = loadSysloggerWithStubs(tmp_dir, "boot-5", function() return big_buf end)
            mocks.advanceTime(0.01)
            local trimmed = readAllFile(current_log)
            check(trimmed:match("^# boot_id=boot%-5\n# %[.-%] %[TRIMMED%]\n") ~= nil,
                "trimmed log preserves boot_id header and adds TRIMMED marker")
            check(#trimmed <= 400 * 1024 and #trimmed >= 350 * 1024,
                "trimmed log stays near 384 KiB target, got " .. tostring(#trimmed))

            -- 14i2. Large (>2 KiB) dmesg delta on EXIT still writes health line at EOF and archives cleanly
            local big_exit_delta = string.rep("<6>[  600.000000] exit burst line\n", 80)
            state, Device, UIManager, powerd = loadSysloggerWithStubs(tmp_dir, "boot-6", function() return "<6>[0.1] start\n" end)
            mocks.advanceTime(0.01)
            local flushLog6 = findUpValue(powerd.beforeSuspend, "flushLog")
            local _, klog_idx6 = findUpValue(flushLog6, "readKernelLog")
            debug.setupvalue(flushLog6, klog_idx6, function() return "<6>[0.1] start\n" .. big_exit_delta end)
            UIManager:quit()
            content = readAllFile(current_log)
            check(content:match("%[EXIT%][^\n]*\n$") ~= nil, "EXIT health line is written after dmesg delta at EOF")
            state, Device, UIManager, powerd = loadSysloggerWithStubs(tmp_dir, "boot-7", function() return "<6>[0.1] boot7\n" end)
            mocks.advanceTime(0.01)
            archives = listBootLogs(log_dir)
            local newest = archives[#archives]
            check(newest ~= nil and newest:match("%-unclean%.log$") == nil,
                "large dmesg delta on EXIT archives cleanly without -unclean, got " .. tostring(newest))

            -- 14i3. 0-byte current.log gets # boot_id= written on flush
            writeAllFile(current_log, "")
            state, Device, UIManager, powerd = loadSysloggerWithStubs(tmp_dir, "boot-8", function() return "<6>[0.1] zero\n" end)
            mocks.advanceTime(0.01)
            content = readAllFile(current_log)
            check(content:match("^# boot_id=boot%-8\n") ~= nil, "0-byte current.log writes boot_id header")

            -- 14i4. Same-boot restart preserves last_anchor across >4 KiB of quiet health lines
            local quiet_pad = string.rep("# [2026-03-01 00:00:00] [TICK] up=100s mem_avail=500MB mem_free=400MB rss=50MB bat=90%\n", 60)
            writeAllFile(current_log, "# boot_id=boot-9\n<6>[1.0] anchor line\n" .. quiet_pad)
            state, Device, UIManager, powerd = loadSysloggerWithStubs(tmp_dir, "boot-9", function()
                return "<6>[1.0] anchor line\n<6>[2.0] new after quiet\n"
            end)
            mocks.advanceTime(0.01)
            content = readAllFile(current_log)
            local _, anchor_cnt = content:gsub("anchor line", "")
            check(anchor_cnt == 1 and content:find("new after quiet", 1, true) ~= nil,
                "same-boot restart preserves anchor across >4 KiB of health lines")

            -- 14i5. Empty klogctl (return 0) returns "" without warning
            local kstate = mocks.reset({ data_dir = tmp_dir .. "/empty_klog" })
            mocks.loadPatch("2-pb-syslogger.lua")
            local kpowerd = require("device"):getPowerDevice()
            local kflush = findUpValue(kpowerd.beforeSuspend, "flushLog")
            local orig_readKlog = findUpValue(kflush, "readKernelLog")
            local orig_klogctl = ffi.C.klogctl
            local klog_zero_ok, klog_zero_err = pcall(function()
                -- Use a stub ffi table on readKernelLog upvalue to simulate klogctl returning 0
                local _, ffi_idx = findUpValue(orig_readKlog, "ffi")
                local fake_ffi = {
                    C = { klogctl = function(act) return act == 10 and 65536 or 0 end },
                    new = ffi.new,
                    string = ffi.string,
                    errno = function() return 1 end,
                }
                debug.setupvalue(orig_readKlog, ffi_idx, fake_ffi)
                local res = orig_readKlog()
                check(res == "", "klogctl returning 0 yields empty string")
                check(#kstate.logs == 0, "klogctl returning 0 does not log warning")
            end)
            if not klog_zero_ok then
                error(klog_zero_err, 0)
            end

            -- 14j. Non-PocketBook device guard is a complete no-op
            local non_pb_dir = tmp_dir .. "/nonpb"
            local np_state = mocks.reset({ is_pocketbook = false, data_dir = non_pb_dir })
            local np_dev = require("device")
            local np_ui = require("ui/uimanager")
            local np_powerd = np_dev:getPowerDevice()
            local orig_wait = np_dev.input.waitEvent
            local orig_bs = np_powerd.beforeSuspend
            local orig_ar = np_powerd.afterResume
            local orig_q = np_ui.quit
            mocks.loadPatch("2-pb-syslogger.lua")
            check(np_dev.input.waitEvent == orig_wait
                and np_powerd.beforeSuspend == orig_bs
                and np_powerd.afterResume == orig_ar
                and np_ui.quit == orig_q
                and #np_state.tasks == 0,
                "non-PocketBook device leaves hooks untouched and schedules no task")
        end)
        mocks.removeDirRecursive(tmp_dir)
        if not ok_all then
            error(err_all, 0)
        end
    end

    -- 15. 2-fb2-prettify.lua
    do
        local tmp_dir = mocks.makeTempDir()
        local function writeFile(path, content)
            local f = assert(io.open(path, "wb"))
            f:write(content)
            f:close()
        end
        local function readFile(path)
            local f = assert(io.open(path, "rb"))
            local s = f:read("*a")
            f:close()
            return s
        end
        local function exists(path)
            local f = io.open(path, "rb")
            if f then
                f:close()
                return true
            end
            return false
        end
        local function clickDialogButton(dlg, label)
            for _, row in ipairs(dlg.buttons or {}) do
                for _, btn in ipairs(row) do
                    if btn.text == label then
                        btn.callback()
                        return true
                    end
                end
            end
            return false
        end

        local ok_all, err_all = pcall(function()
            local state = mocks.reset()
            mocks.loadPatch("2-fb2-prettify.lua")
            local ReaderHighlight = require("apps/reader/modules/readerhighlight")
            local ReaderMenu = require("apps/reader/modules/readermenu")
            local menu_order = require("ui/elements/reader_menu_order")

            local reloads = 0
            local ui = {
                document = { file = tmp_dir .. "/book.epub", is_fb2 = false },
                reloadDocument = function(_, after_close, _, after_open)
                    reloads = reloads + 1
                    if after_close then after_close() end
                    if after_open then after_open() end
                end,
            }
            local closed_hl = 0
            local hl = setmetatable({
                ui = ui,
                selected_text = { text = "***" },
                onClose = function() closed_hl = closed_hl + 1 end,
            }, { __index = ReaderHighlight })
            hl:init()

            local menu = ReaderMenu:new{ menu_items = {}, ui = ui }
            menu:setUpdateItemTable()
            menu:setUpdateItemTable()

            -- 15a. Highlight button & Tools menu visibility (.epub, plain .fb2, .fb2.zip, multi-line)
            local btn = hl._highlight_buttons["09_fb2_mark_subtitle"](hl)
            check(btn.show_in_highlight_dialog_func() == false,
                "highlight button hidden for non-FB2 document")

            local prettify_item = menu.menu_items["fb2_prettify"]
            check(prettify_item ~= nil and prettify_item.text == "Prettify FB2",
                "Reader Tools menu registers Prettify FB2 item")
            check(menu_order.tools[1] == "fb2_prettify" and menu_order.tools[2] == "----------------------------"
                and #menu_order.tools == 3,
                "fb2_prettify inserted once before separator in reader_menu_order.tools")
            check(prettify_item.enabled_func() == false,
                "Prettify FB2 disabled for .epub document")

            ui.document = nil
            check(prettify_item.enabled_func() == false,
                "Prettify FB2 disabled when document is nil")

            ui.document = { file = tmp_dir .. "/book.fb2", is_fb2 = true }
            btn = hl._highlight_buttons["09_fb2_mark_subtitle"](hl)
            check(btn.show_in_highlight_dialog_func() == true,
                "highlight button shown for plain .fb2 document")
            check(prettify_item.enabled_func() == true,
                "Prettify FB2 enabled for plain .fb2 document")

            ui.document = { file = tmp_dir .. "/book.fb2.zip", is_fb2 = true }
            check(prettify_item.enabled_func() == true,
                "Prettify FB2 enabled for .fb2.zip document")
            hl.selected_text = { text = "***\n---" }
            btn = hl._highlight_buttons["09_fb2_mark_subtitle"](hl)
            check(btn.show_in_highlight_dialog_func() == false,
                "highlight button hidden for multi-line .fb2.zip selection")

            hl.selected_text = { text = "  +++  " }
            btn = hl._highlight_buttons["09_fb2_mark_subtitle"](hl)
            check(btn.show_in_highlight_dialog_func() == true,
                "highlight button shown for single-line .fb2.zip selection")

            btn.callback()
            check(closed_hl == 1 and #state.shown_widgets == 1,
                "highlight button closes highlight and opens InputDialog")
            local dlg = state.shown_widgets[1]
            check(dlg.input == "+++", "highlight InputDialog pre-fills trimmed selection")
            check(clickDialogButton(dlg, "Cancel"), "InputDialog has Cancel button")
            check(#state.closed_widgets == 1 and reloads == 0, "Cancel closes dialog without reloading")

            -- Helper to track archive rename in mock state
            local saved_rename = os.rename
            local renamed_pairs = {}
            os.rename = function(src, dst)
                table.insert(renamed_pairs, { src = src, dst = dst })
                if state.archives[src] then
                    state.archives[dst] = state.archives[src]
                    state.archives[src] = nil
                end
                return saved_rename(src, dst)
            end

            local ok_zip, err_zip = pcall(function()
                -- 15b. Full UTF-8 .fb2.zip subtitle rewrite (body-only, inline tags, NBSP, entities, attrs, extra entries) + zero-match
                local zip_fb2 = tmp_dir .. "/utf8.fb2.zip"
                writeFile(zip_fb2, "ORIGZIP")
                local utf8_xml = '<?xml version="1.0" encoding="utf-8"?>\n'
                    .. '<FictionBook>\n'
                    .. '<description><annotation><p>***</p></annotation></description>\n'
                    .. '<body>\n'
                    .. '<title><p>***</p></title>\n'
                    .. '<!-- <p>***</p> -->\n'
                    .. '<![CDATA[<p>***</p>]]>\n'
                    .. '<section>\n'
                    .. '<p>***</p>\n'
                    .. '<p>  \194\160***\194\160  </p>\n'
                    .. '<p>&nbsp;***&nbsp;</p>\n'
                    .. '<p id="s1"><strong><emphasis>***</emphasis></strong></p>\n'
                    .. '<p>&#42;&#42;&#42;</p>\n'
                    .. '<p><a l:href="#n1">***</a></p>\n'
                    .. '<p>Text *** more</p>\n'
                    .. '<poem><stanza><v>***</v></stanza></poem>\n'
                    .. '<p/>\n'
                    .. '</section>\n'
                    .. '</body>\n'
                    .. '<binary id="img.png"><p>***</p></binary>\n'
                    .. '</FictionBook>\n'
                state.archives[zip_fb2] = {
                    { path = "notes.txt", mode = "file", data = "keep me verbatim" },
                    { path = "book.fb2", mode = "file", data = utf8_xml },
                }
                local fsync_file_before = state.counts.fsync_file
                local fsync_dir_before = state.counts.fsync_dir
                reloads = 0
                renamed_pairs = {}
                ui.document = { file = zip_fb2, is_fb2 = true }
                hl.selected_text = { text = "***" }
                btn = hl._highlight_buttons["09_fb2_mark_subtitle"](hl)
                btn.callback()
                dlg = state.shown_widgets[#state.shown_widgets]
                check(dlg.input == "***", "InputDialog pre-fills ***")
                clickDialogButton(dlg, "Convert")

                local entries = state.archives[zip_fb2]
                local rewritten = entries[2].data
                check(reloads == 1
                    and #renamed_pairs == 1
                    and state.counts.fsync_file == fsync_file_before + 1
                    and state.counts.fsync_dir == fsync_dir_before + 1
                    and not exists(zip_fb2 .. ".prettify.tmp"),
                    ".fb2.zip rewritten atomically via temp rename with fsyncOpenedFile + fsyncDirectory and reloads document")
                check(#entries == 2 and entries[1].path == "notes.txt" and entries[1].data == "keep me verbatim",
                    ".fb2.zip preserves unrelated archive entries verbatim")
                check(rewritten:find("<annotation><p>***</p></annotation>", 1, true) ~= nil,
                    "leaves <description> untouched")
                check(rewritten:find("<title><p>***</p></title>", 1, true) ~= nil,
                    "leaves <title> untouched")
                check(rewritten:find("<!-- <p>***</p> -->", 1, true) ~= nil,
                    "leaves XML comments untouched")
                check(rewritten:find("<![CDATA[<p>***</p>]]>", 1, true) ~= nil,
                    "leaves CDATA untouched in subtitle conversion")
                check(rewritten:find('<p><a l:href="#n1">***</a></p>', 1, true) ~= nil,
                    "leaves <p> with non-formatting inline tags untouched")
                check(rewritten:find('<p/>', 1, true) ~= nil,
                    "leaves self-closing <p/> untouched")
                check(rewritten:find('<binary id="img.png"><p>***</p></binary>', 1, true) ~= nil,
                    "leaves <binary> untouched")
                check(rewritten:find('<subtitle id="s1">***</subtitle>', 1, true) ~= nil,
                    "preserves id attribute and unwraps strong/emphasis wrappers")
                local _, sub_count = rewritten:gsub("<subtitle[^>]*>%*%*%*</subtitle>", "")
                check(sub_count == 5, "replaced exactly 5 matching body <p> lines, got " .. tostring(sub_count))
                local toast = state.shown_widgets[#state.shown_widgets]
                check(toast.text == "Replaced 5 lines with <subtitle>" and toast.timeout == 2,
                    "shows replacement count toast")

                -- Zero-match path leaves archive and reloadDocument untouched
                reloads = 0
                renamed_pairs = {}
                local before_zero = entries[2].data
                btn.callback()
                dlg = state.shown_widgets[#state.shown_widgets]
                dlg._text = "###"
                clickDialogButton(dlg, "Convert")
                check(reloads == 0 and #renamed_pairs == 0 and state.archives[zip_fb2][2].data == before_zero,
                    "zero matches skip rewrite and reload")
                check(state.shown_widgets[#state.shown_widgets].text == "No matching <p> lines found",
                    "zero matches show clear toast")

                -- 15c. Plain .fb2 Convert-to-subtitle atomic write + fsync_file + fsync_dir
                local plain_sub_fb2 = tmp_dir .. "/plain_sub.fb2"
                local plain_sub_xml = '<?xml version="1.0" encoding="utf-8"?>\n'
                    .. '<FictionBook><body><section>'
                    .. '<p>Глава</p>'
                    .. '<p id="b2"><strong>\194\160• • •\194\160</strong></p>'
                    .. '</section></body></FictionBook>'
                writeFile(plain_sub_fb2, plain_sub_xml)
                fsync_file_before = state.counts.fsync_file
                fsync_dir_before = state.counts.fsync_dir
                reloads = 0
                renamed_pairs = {}
                ui.document = { file = plain_sub_fb2, is_fb2 = true }
                hl.selected_text = { text = "• • •" }
                btn = hl._highlight_buttons["09_fb2_mark_subtitle"](hl)
                btn.callback()
                dlg = state.shown_widgets[#state.shown_widgets]
                clickDialogButton(dlg, "Convert")
                local plain_sub_out = readFile(plain_sub_fb2)
                check(reloads == 1
                    and #renamed_pairs == 1
                    and state.counts.fsync_file == fsync_file_before + 1
                    and state.counts.fsync_dir == fsync_dir_before + 1
                    and not exists(plain_sub_fb2 .. ".prettify.tmp"),
                    "plain .fb2 subtitle rewrite uses atomic temp rename with fsyncOpenedFile + fsyncDirectory")
                check(plain_sub_out:find('<subtitle id="b2">• • •</subtitle>', 1, true) ~= nil
                    and plain_sub_out:find("<p>Глава</p>", 1, true) ~= nil,
                    "plain .fb2 converts non-ASCII separator and preserves Cyrillic text")
                check(state.shown_widgets[#state.shown_widgets].text == "Replaced 1 line with <subtitle>",
                    "singular toast for 1 replacement")

                -- 15d. Archive write failure removes temp file, preserves original, and shows error toast
                local fail_zip = tmp_dir .. "/fail.fb2.zip"
                writeFile(fail_zip, "ORIGFAIL")
                local orig_fail_xml = '<?xml version="1.0" encoding="utf-8"?><FictionBook><body><section><p>+++</p></section></body></FictionBook>'
                state.archives[fail_zip] = {
                    { path = "book.fb2", mode = "file", data = orig_fail_xml },
                }
                ui.document = { file = fail_zip, is_fb2 = true }
                hl.selected_text = { text = "+++" }
                state.archiver_write_fail = "add"
                btn = hl._highlight_buttons["09_fb2_mark_subtitle"](hl)
                btn.callback()
                dlg = state.shown_widgets[#state.shown_widgets]
                clickDialogButton(dlg, "Convert")
                state.archiver_write_fail = nil
                check(not exists(fail_zip .. ".prettify.tmp")
                    and state.archives[fail_zip][1].data == orig_fail_xml
                    and state.shown_widgets[#state.shown_widgets].text == "Failed to update FB2 file",
                    "archive write failure removes temp file, preserves original, and shows error toast")

                -- 15e. Non-UTF-8 XML encoding (windows-1251 and UTF-16LE BOM) rejected for both subtitle and prettify
                local cp1251_zip = tmp_dir .. "/cp1251.fb2.zip"
                writeFile(cp1251_zip, "ORIG1251")
                local cp1251_xml = '<?xml version="1.0" encoding="windows-1251"?><FictionBook><body><section><p>- "test"...</p><p>***</p></section></body></FictionBook>'
                state.archives[cp1251_zip] = {
                    { path = "book.fb2", mode = "file", data = cp1251_xml },
                }
                ui.document = { file = cp1251_zip, is_fb2 = true }
                hl.selected_text = { text = "***" }
                reloads = 0
                renamed_pairs = {}
                btn = hl._highlight_buttons["09_fb2_mark_subtitle"](hl)
                btn.callback()
                dlg = state.shown_widgets[#state.shown_widgets]
                clickDialogButton(dlg, "Convert")
                check(reloads == 0
                    and #renamed_pairs == 0
                    and state.archives[cp1251_zip][1].data == cp1251_xml
                    and state.shown_widgets[#state.shown_widgets].text == "Only UTF-8 FB2 files are supported",
                    "windows-1251 .fb2.zip rejected by subtitle conversion without modifying archive")

                prettify_item.callback()
                local cbox1251 = state.shown_widgets[#state.shown_widgets]
                check(cbox1251 and cbox1251._is_confirmbox, "Prettify FB2 shows ConfirmBox")
                cbox1251.ok_callback()
                check(reloads == 0
                    and #renamed_pairs == 0
                    and state.archives[cp1251_zip][1].data == cp1251_xml
                    and state.shown_widgets[#state.shown_widgets].text == "Only UTF-8 FB2 files are supported",
                    "windows-1251 .fb2.zip rejected by Prettify FB2 without modifying archive")

                local utf16_fb2 = tmp_dir .. "/utf16le.fb2"
                local utf16_bytes = "\255\254<\0?\0x\0m\0l\0>\0"
                writeFile(utf16_fb2, utf16_bytes)
                ui.document = { file = utf16_fb2, is_fb2 = true }
                prettify_item.callback()
                state.shown_widgets[#state.shown_widgets].ok_callback()
                check(reloads == 0
                    and #renamed_pairs == 0
                    and readFile(utf16_fb2) == utf16_bytes
                    and state.shown_widgets[#state.shown_widgets].text == "Only UTF-8 FB2 files are supported",
                    "UTF-16LE BOM .fb2 rejected by Prettify FB2 without modifying file")

                -- 15f. Prettify FB2 ConfirmBox cancel + full Russian typography rules on plain .fb2
                local NBSP = "\194\160"
                local LAQUO = "\194\171"
                local RAQUO = "\194\187"
                local MDASH = "\226\128\148"
                local NDASH = "\226\128\147"
                local RSQUO = "\226\128\153"
                local LDQUO = "\226\128\156"
                local RDQUO = "\226\128\157"
                local BDQUO = "\226\128\158"
                local ELLIPSIS = "\226\128\166"

                local pretty_fb2 = tmp_dir .. "/pretty.fb2"
                local pretty_src = '<?xml version="1.0" encoding="utf-8"?>\n'
                    .. '<FictionBook>\n'
                    .. '<description><annotation><p>- "Не трогать" ... O\'Brian</p></annotation></description>\n'
                    .. '<body>\n'
                    .. '<title><p>"Глава 1" - начало...</p></title>\n'
                    .. '<!-- <p>- "Комментарий"...</p> -->\n'
                    .. '<section>\n'
                    .. '<p>- Привет</p>\n'
                    .. '<p>-- Привет</p>\n'
                    .. '<p>' .. NDASH .. ' Привет</p>\n'
                    .. '<p>-Привет</p>\n'
                    .. '<p>-"Привет"</p>\n'
                    .. '<p>- <emphasis>Привет</emphasis></p>\n'
                    .. '<p>-5</p>\n'
                    .. '<p>-• слово</p>\n'
                    .. '<p>-' .. MDASH .. ' слово</p>\n'
                    .. '<p>---</p>\n'
                    .. '<p>- - -</p>\n'
                    .. '<p>• • •</p>\n'
                    .. '<p>слова - другие</p>\n'
                    .. '<p>слова -- другие</p>\n'
                    .. '<p>слова ' .. NDASH .. ' другие</p>\n'
                    .. '<p>привет, - сказал он</p>\n'
                    .. '<p>слова - <emphasis>другие</emphasis></p>\n'
                    .. '<p>кое-что в 2020-2025</p>\n'
                    .. '<p>600-800, 1.5-2.5, (10-20), 10-15%, 3-5-летний, 600-800 - это много</p>\n'
                    .. '<p>2026-12-29, 8-800-555-35-35, 1-2-3, A1-2, v2-3, 1-2a, Т-34, 10-й, 10--20, <code>600-800</code></p>\n'
                    .. '<p>"простой" и ' .. LDQUO .. 'English' .. RDQUO .. '</p>\n'
                    .. '<p>"он сказал "привет" тихо"</p>\n'
                    .. '<p>' .. LAQUO .. 'Он сказал: ' .. LAQUO .. 'Привет' .. RAQUO .. ' и ушёл' .. RAQUO .. '</p>\n'
                    .. '<p>' .. LAQUO .. 'Он сказал: ' .. LAQUO .. 'Привет' .. RAQUO .. RAQUO .. '</p>\n'
                    .. '<p>' .. LAQUO .. 'Он сказал: <emphasis>' .. LAQUO .. 'Привет' .. RAQUO .. '</emphasis>' .. RAQUO .. '</p>\n'
                    .. '<p>"Она сказала: ' .. LAQUO .. 'Привет' .. RAQUO .. '"</p>\n'
                    .. '<p>' .. LAQUO .. 'Первая цитата ' .. MDASH .. ' ' .. LAQUO .. 'Вторая' .. RAQUO .. '</p>\n'
                    .. '<p>' .. LAQUO .. 'а' .. RAQUO .. ' и ' .. LAQUO .. 'б' .. RAQUO .. '</p>\n'
                    .. '<p>' .. LAQUO .. 'экран 24"' .. RAQUO .. '</p>\n'
                    .. '<p>"слово <emphasis>внутри"</emphasis> и "<emphasis>начало</emphasis> конец"</p>\n'
                    .. '<p>экран 24"</p>\n'
                    .. '<p>подожди... еще....</p>\n'
                    .. '<p>Привет . . . пока</p>\n'
                    .. '<p>O\'Brian, д\'Артаньян, O&apos;Brian, d\'été, \'слово\', 5\'10", <code>O\'Brian - "x"...</code></p>\n'
                    .. '<p>  текст\t\nс   пробелами , ( внутри ) [ тут ] и ...  </p>\n'
                    .. '<p id="a1">A &amp; B &lt; C &gt; D <![CDATA[- "raw"...]]></p>\n'
                    .. '<subtitle>- "Сцена"...</subtitle>\n'
                    .. '<poem><stanza><v>- "Стих" - строка...</v></stanza><text-author>O\'Brian - автор</text-author></poem>\n'
                    .. '</section>\n'
                    .. '</body>\n'
                    .. '<binary id="cover.jpg"><p>- "Не трогать"...</p></binary>\n'
                    .. '</FictionBook>\n'
                writeFile(pretty_fb2, pretty_src)
                ui.document = { file = pretty_fb2, is_fb2 = true }

                -- Opening ConfirmBox without confirming makes no edits
                reloads = 0
                renamed_pairs = {}
                prettify_item.callback()
                local cbox = state.shown_widgets[#state.shown_widgets]
                check(cbox and cbox._is_confirmbox and type(cbox.ok_callback) == "function",
                    "Prettify FB2 opens ConfirmBox")
                check(reloads == 0 and #renamed_pairs == 0 and readFile(pretty_fb2) == pretty_src,
                    "canceling ConfirmBox leaves file untouched")

                -- Confirming rewrites atomically with fsync_file + fsync_dir
                fsync_file_before = state.counts.fsync_file
                fsync_dir_before = state.counts.fsync_dir
                cbox.ok_callback()
                local out = readFile(pretty_fb2)
                check(reloads == 1
                    and #renamed_pairs == 1
                    and state.counts.fsync_file == fsync_file_before + 1
                    and state.counts.fsync_dir == fsync_dir_before + 1
                    and not exists(pretty_fb2 .. ".prettify.tmp"),
                    "Prettify FB2 rewrites plain .fb2 atomically with fsyncOpenedFile + fsyncDirectory")

                -- Scope preserved
                check(out:find('<description><annotation><p>- "Не трогать" ... O\'Brian</p></annotation></description>', 1, true) ~= nil,
                    "Prettify FB2 skips <description>")
                check(out:find('<!-- <p>- "Комментарий"...</p> -->', 1, true) ~= nil,
                    "Prettify FB2 skips XML comments")
                check(out:find('<binary id="cover.jpg"><p>- "Не трогать"...</p></binary>', 1, true) ~= nil,
                    "Prettify FB2 skips <binary>")
                check(out:find('<p id="a1">A &amp; B &lt; C &gt; D <![CDATA[- "raw"...]]></p>', 1, true) ~= nil,
                    "Prettify FB2 preserves &amp;/&lt;/&gt;, attributes, and CDATA")
                check(out:find('<title><p>' .. LAQUO .. 'Глава 1' .. RAQUO .. NBSP .. MDASH .. ' начало' .. ELLIPSIS .. '</p></title>', 1, true) ~= nil,
                    "Prettify FB2 formats <title> inside <body>")

                -- Dialogue dashes and non-dialogue exclusions
                local _, dlg_privet = out:gsub("<p>" .. MDASH .. NBSP .. "Привет</p>", "")
                check(dlg_privet == 4, "normalizes -, --, en-dash, and -Привет dialogue starts, got " .. tostring(dlg_privet))
                check(out:find("<p>" .. MDASH .. NBSP .. LAQUO .. "Привет" .. RAQUO .. "</p>", 1, true) ~= nil,
                    'normalizes -"Привет" dialogue start')
                check(out:find("<p>" .. MDASH .. NBSP .. "<emphasis>Привет</emphasis></p>", 1, true) ~= nil,
                    "normalizes dialogue dash before inline <emphasis>")
                check(out:find("<p>-5</p>", 1, true) ~= nil
                    and out:find("<p>-• слово</p>", 1, true) ~= nil
                    and out:find("<p>-" .. MDASH .. " слово</p>", 1, true) ~= nil
                    and out:find("<p>---</p>", 1, true) ~= nil
                    and out:find("<p>- - -</p>", 1, true) ~= nil
                    and out:find("<p>• • •</p>", 1, true) ~= nil,
                    "leaves negative numbers, non-letter dash prefixes, and separator lines untouched")

                -- Inline dashes and hyphenated words/ranges
                local _, inline_dash_cnt = out:gsub("<p>слова" .. NBSP .. MDASH .. " другие</p>", "")
                check(inline_dash_cnt == 3, "normalizes spaced -, --, and en-dash inline dashes, got " .. tostring(inline_dash_cnt))
                check(out:find("<p>привет," .. NBSP .. MDASH .. " сказал он</p>", 1, true) ~= nil,
                    "normalizes punctuation + dash + space")
                check(out:find("<p>слова" .. NBSP .. MDASH .. " <emphasis>другие</emphasis></p>", 1, true) ~= nil,
                    "normalizes inline dash before inline <emphasis>")
                check(out:find("<p>кое-что в 2020" .. NDASH .. "2025</p>", 1, true) ~= nil,
                    "leaves compound words untouched while converting numeric ranges to en-dash")
                check(out:find("<p>600" .. NDASH .. "800, 1.5" .. NDASH .. "2.5, (10" .. NDASH .. "20), 10" .. NDASH .. "15%, 3" .. NDASH .. "5-летний, 600" .. NDASH .. "800" .. NBSP .. MDASH .. " это много</p>", 1, true) ~= nil,
                    "converts standalone numeric ranges to en-dash")
                check(out:find("<p>2026-12-29, 8-800-555-35-35, 1-2-3, A1-2, v2-3, 1-2a, Т-34, 10-й, 10--20, <code>600-800</code></p>", 1, true) ~= nil,
                    "leaves dates, phone numbers, codes, double hyphens, and <code> ranges untouched")

                -- Quotes and nested quotes
                check(out:find("<p>" .. LAQUO .. "простой" .. RAQUO .. " и " .. LAQUO .. "English" .. RAQUO .. "</p>", 1, true) ~= nil,
                    "converts straight and English curly quotes to guillemets")
                check(out:find("<p>" .. LAQUO .. "он сказал " .. BDQUO .. "привет" .. LDQUO .. " тихо" .. RAQUO .. "</p>", 1, true) ~= nil,
                    "converts nested quotes to Russian low-9/left-double quotes")
                check(out:find("<p>" .. LAQUO .. "Он сказал: " .. BDQUO .. "Привет" .. LDQUO .. " и ушёл" .. RAQUO .. "</p>", 1, true) ~= nil
                    and out:find("<p>" .. LAQUO .. "Он сказал: " .. BDQUO .. "Привет" .. LDQUO .. RAQUO .. "</p>", 1, true) ~= nil
                    and out:find("<p>" .. LAQUO .. "Он сказал: <emphasis>" .. BDQUO .. "Привет" .. LDQUO .. "</emphasis>" .. RAQUO .. "</p>", 1, true) ~= nil
                    and out:find("<p>" .. LAQUO .. "Она сказала: " .. BDQUO .. "Привет" .. LDQUO .. RAQUO .. "</p>", 1, true) ~= nil,
                    "converts nested guillemets inside closed outer quotes to Russian low-9/left-double quotes")
                check(out:find("<p>" .. LAQUO .. "Первая цитата" .. NBSP .. MDASH .. " " .. LAQUO .. "Вторая" .. RAQUO .. "</p>", 1, true) ~= nil
                    and out:find("<p>" .. LAQUO .. "а" .. RAQUO .. " и " .. LAQUO .. "б" .. RAQUO .. "</p>", 1, true) ~= nil
                    and out:find("<p>" .. LAQUO .. 'экран 24"' .. RAQUO .. "</p>", 1, true) ~= nil,
                    "leaves unclosed outer guillemets, sibling guillemets, and stray inch marks untouched")
                check(out:find("<p>" .. LAQUO .. "слово <emphasis>внутри" .. RAQUO .. "</emphasis> и " .. LAQUO .. "<emphasis>начало</emphasis> конец" .. RAQUO .. "</p>", 1, true) ~= nil,
                    "pairs quotes across inline tags")
                check(out:find('<p>экран 24"</p>', 1, true) ~= nil,
                    "leaves stray unmatched inch quote untouched")

                -- Ellipses, apostrophes, and <code>
                check(out:find("<p>подожди" .. ELLIPSIS .. " еще" .. ELLIPSIS .. "</p>", 1, true) ~= nil,
                    "converts 3+ dots to single ellipsis")
                check(out:find("<p>Привет" .. ELLIPSIS .. " пока</p>", 1, true) ~= nil,
                    "collapses spaced . . . into single ellipsis on first pass")
                check(out:find("<p>O" .. RSQUO .. "Brian, д" .. RSQUO .. "Артаньян, O" .. RSQUO .. "Brian, d" .. RSQUO .. "été, 'слово', 5'10\", <code>O'Brian - \"x\"...</code></p>", 1, true) ~= nil,
                    "replaces intra-word apostrophes with U+2019 while leaving single-quoted words, feet/inches, and <code> untouched")

                -- Whitespace cleanup (keeps space before ellipsis)
                check(out:find("<p>текст с пробелами, (внутри) [тут] и " .. ELLIPSIS .. "</p>", 1, true) ~= nil,
                    "cleans up whitespace and bracket/punctuation spacing while keeping space before ellipsis")

                -- Subtitle, poem verse, and text-author containers
                check(out:find("<subtitle>" .. MDASH .. NBSP .. LAQUO .. "Сцена" .. RAQUO .. ELLIPSIS .. "</subtitle>", 1, true) ~= nil,
                    "prettifies <subtitle>")
                check(out:find("<v>" .. MDASH .. NBSP .. LAQUO .. "Стих" .. RAQUO .. NBSP .. MDASH .. " строка" .. ELLIPSIS .. "</v>", 1, true) ~= nil,
                    "prettifies <v>")
                check(out:find("<text-author>O" .. RSQUO .. "Brian" .. NBSP .. MDASH .. " автор</text-author>", 1, true) ~= nil,
                    "prettifies <text-author>")

                -- Pass-2 idempotency
                reloads = 0
                renamed_pairs = {}
                prettify_item.callback()
                state.shown_widgets[#state.shown_widgets].ok_callback()
                check(reloads == 0 and #renamed_pairs == 0 and readFile(pretty_fb2) == out,
                    "second Prettify FB2 pass is strictly idempotent")
                check(state.shown_widgets[#state.shown_widgets].text == "FB2 typography is already clean",
                    "second pass shows already-clean toast")

                -- 15g. Prettify FB2 on .fb2.zip preserves unrelated entries and rewrites atomically
                local pretty_zip = tmp_dir .. "/pretty.fb2.zip"
                writeFile(pretty_zip, "ORIGPZIP")
                state.archives[pretty_zip] = {
                    { path = "meta.txt", mode = "file", data = "verbatim" },
                    { path = "novel.fb2", mode = "file", data = '<?xml version="1.0" encoding="utf-8"?><FictionBook><body><section><p>- "O\'Brian"...</p></section></body></FictionBook>' },
                }
                ui.document = { file = pretty_zip, is_fb2 = true }
                fsync_file_before = state.counts.fsync_file
                fsync_dir_before = state.counts.fsync_dir
                reloads = 0
                renamed_pairs = {}
                prettify_item.callback()
                state.shown_widgets[#state.shown_widgets].ok_callback()
                local zentries = state.archives[pretty_zip]
                check(reloads == 1
                    and #renamed_pairs == 1
                    and state.counts.fsync_file == fsync_file_before + 1
                    and state.counts.fsync_dir == fsync_dir_before + 1
                    and not exists(pretty_zip .. ".prettify.tmp"),
                    "Prettify FB2 rewrites .fb2.zip atomically with fsyncOpenedFile + fsyncDirectory")
                check(#zentries == 2 and zentries[1].path == "meta.txt" and zentries[1].data == "verbatim",
                    "Prettify FB2 preserves unrelated zip entries")
                check(zentries[2].data:find("<p>" .. MDASH .. NBSP .. LAQUO .. "O" .. RSQUO .. "Brian" .. RAQUO .. ELLIPSIS .. "</p>", 1, true) ~= nil,
                    "Prettify FB2 formats .fb2.zip body paragraph")
                check(state.shown_widgets[#state.shown_widgets].text == "Prettified 1 paragraph",
                    "singular toast for 1 prettified paragraph")

                -- 15h. Prettify FB2 also converts default *** <p> separators (with/without spaces/NBSP) to <subtitle>***</subtitle>
                local combo_fb2 = tmp_dir .. "/combo.fb2"
                local combo_src = '<?xml version="1.0" encoding="utf-8"?>\n'
                    .. '<FictionBook>\n'
                    .. '<description><annotation><p>***</p></annotation></description>\n'
                    .. '<body>\n'
                    .. '<!-- <p>***</p> -->\n'
                    .. '<section>\n'
                    .. '<title><p>***</p><p>- "Глава"</p></title>\n'
                    .. '<p>***</p>\n'
                    .. '<p>* * *</p>\n'
                    .. '<p> *  *   * </p>\n'
                    .. '<p>*&nbsp;*&nbsp;*</p>\n'
                    .. '<p id="sep"><strong>* * *</strong></p>\n'
                    .. '<p>&#42; &#42; &#42;</p>\n'
                    .. '<p>**</p>\n'
                    .. '<p>****</p>\n'
                    .. '<p>* * * *</p>\n'
                    .. '<p>*** text</p>\n'
                    .. '<p>* * *<a l:href="#n1">1</a></p>\n'
                    .. '<p>- "Привет"...</p>\n'
                    .. '</section>\n'
                    .. '</body>\n'
                    .. '<binary id="c"><p>***</p></binary>\n'
                    .. '</FictionBook>\n'
                writeFile(combo_fb2, combo_src)
                ui.document = { file = combo_fb2, is_fb2 = true }
                reloads = 0
                renamed_pairs = {}
                prettify_item.callback()
                state.shown_widgets[#state.shown_widgets].ok_callback()
                local combo_out = readFile(combo_fb2)
                check(reloads == 1 and #renamed_pairs == 1,
                    "Prettify FB2 combined rewrite performs single atomic write and reload")
                check(combo_out:find('<subtitle id="sep">***</subtitle>', 1, true) ~= nil,
                    "Prettify FB2 preserves attributes and normalizes inline-wrapped * * * to <subtitle>***</subtitle>")
                local _, combo_sub_cnt = combo_out:gsub("<subtitle[^>]*>%*%*%*</subtitle>", "")
                check(combo_sub_cnt == 6,
                    "Prettify FB2 converts all 6 default *** variants, got " .. tostring(combo_sub_cnt))
                check(combo_out:find('<title><p>***</p><p>' .. MDASH .. NBSP .. LAQUO .. 'Глава' .. RAQUO .. '</p></title>', 1, true) ~= nil,
                    "Prettify FB2 skips *** inside <title> while still prettifying sibling <title><p>")
                check(combo_out:find('<p>**</p>', 1, true) ~= nil
                    and combo_out:find('<p>****</p>', 1, true) ~= nil
                    and combo_out:find('<p>* * * *</p>', 1, true) ~= nil
                    and combo_out:find('<p>*** text</p>', 1, true) ~= nil
                    and combo_out:find('<p>* * *<a l:href="#n1">1</a></p>', 1, true) ~= nil
                    and combo_out:find('<description><annotation><p>***</p></annotation></description>', 1, true) ~= nil
                    and combo_out:find('<!-- <p>***</p> -->', 1, true) ~= nil
                    and combo_out:find('<binary id="c"><p>***</p></binary>', 1, true) ~= nil,
                    "Prettify FB2 leaves non-3-star, mixed, link, <description>, comment, and <binary> <p> untouched")
                check(state.shown_widgets[#state.shown_widgets].text == "Prettified 2 paragraphs, converted 6 subtitles",
                    "combined toast reports both prettified paragraphs and converted subtitles, got "
                        .. tostring(state.shown_widgets[#state.shown_widgets].text))

                -- Pass-2 idempotency on combined file
                reloads = 0
                renamed_pairs = {}
                prettify_item.callback()
                state.shown_widgets[#state.shown_widgets].ok_callback()
                check(reloads == 0 and #renamed_pairs == 0 and readFile(combo_fb2) == combo_out,
                    "second Prettify FB2 pass on combined file is idempotent")
                check(state.shown_widgets[#state.shown_widgets].text == "FB2 typography is already clean",
                    "second pass on combined file shows already-clean toast")

                -- Subtitles-only toasts (singular and plural)
                local sub1_fb2 = tmp_dir .. "/sub1.fb2"
                writeFile(sub1_fb2, '<?xml version="1.0" encoding="utf-8"?><FictionBook><body><section><p>Чистый текст.</p><p>* * *</p></section></body></FictionBook>')
                ui.document = { file = sub1_fb2, is_fb2 = true }
                reloads = 0
                prettify_item.callback()
                state.shown_widgets[#state.shown_widgets].ok_callback()
                check(reloads == 1 and readFile(sub1_fb2):find("<subtitle>***</subtitle>", 1, true) ~= nil,
                    "Prettify FB2 converts single *** subtitle when typography is already clean")
                check(state.shown_widgets[#state.shown_widgets].text == "Converted 1 subtitle",
                    "singular subtitle-only toast")

                local sub2_fb2 = tmp_dir .. "/sub2.fb2"
                writeFile(sub2_fb2, '<?xml version="1.0" encoding="utf-8"?><FictionBook><body><section><p>***</p><p>*' .. NBSP .. '*' .. NBSP .. '*</p></section></body></FictionBook>')
                ui.document = { file = sub2_fb2, is_fb2 = true }
                reloads = 0
                prettify_item.callback()
                state.shown_widgets[#state.shown_widgets].ok_callback()
                check(reloads == 1, "Prettify FB2 converts multiple *** subtitles when typography is already clean")
                check(state.shown_widgets[#state.shown_widgets].text == "Converted 2 subtitles",
                    "plural subtitle-only toast")
            end)
            os.rename = saved_rename
            if not ok_zip then
                error(err_zip, 0)
            end
        end)
        mocks.removeDirRecursive(tmp_dir)
        if not ok_all then
            error(err_all, 0)
        end
    end

    -- 16. 2-pb-patch-sync.lua
    do
        local MANIFEST_URL = "https://api.github.com/repos/dmalinovsky/KOReader.patches/contents?ref=main"

        local function blobSha(data)
            return mocks.sha1("blob " .. #data .. "\0" .. data)
        end

        local function makeManifestJson(items)
            local parts = {}
            for i = 1, #items do
                local it = items[i]
                parts[i] = string.format(
                    '{"type":"%s","name":"%s","size":%d,"sha":"%s","download_url":"%s"}',
                    it.type or "file",
                    it.name,
                    it.size or #(it.content or ""),
                    it.sha or blobSha(it.content or ""),
                    it.download_url or ("https://raw.example/" .. it.name)
                )
            end
            return "[" .. table.concat(parts, ",") .. "]"
        end

        local function writeFile(path, data)
            local f = assert(io.open(path, "wb"))
            f:write(data)
            f:close()
        end

        local function readFile(path)
            local f = io.open(path, "rb")
            if not f then return nil end
            local d = f:read("*a")
            f:close()
            return d
        end

        local function hasInkviewCall(state, fn, v)
            for _, call in ipairs(state.inkview_calls) do
                if call.fn == fn and (v == nil or call.v == v) then
                    return true
                end
            end
            return false
        end

        local function requestedUrl(state, url)
            for _, req in ipairs(state.http_requests) do
                if req.url == url then
                    return true
                end
            end
            return false
        end

        -- 16a. Non-PocketBook skips menu and Dispatcher
        do
            local state = mocks.reset({ is_pocketbook = false })
            mocks.loadPatch("2-pb-patch-sync.lua")
            local fm_menu = require("apps/filemanager/filemanagermenu"):new{ menu_items = {} }
            fm_menu:setUpdateItemTable()
            check(fm_menu.menu_items.pb_patch_sync == nil, "patch-sync: non-PocketBook skips menu item")
            check(state.dispatcher_actions.pb_patch_sync == nil, "patch-sync: non-PocketBook skips Dispatcher action")
        end

        -- 16b. Menu placement in both menus + Dispatcher registration
        do
            local state = mocks.reset({ wifi_on = false })
            mocks.loadPatch("2-pb-patch-sync.lua")
            local fm_menu = require("apps/filemanager/filemanagermenu"):new{ menu_items = {} }
            local reader_menu = require("apps/reader/modules/readermenu"):new{ menu_items = {} }
            fm_menu:setUpdateItemTable()
            reader_menu:setUpdateItemTable()
            local fm_order = require("ui/elements/filemanager_menu_order")
            local reader_order = require("ui/elements/reader_menu_order")
            check(state.dispatcher_actions.pb_patch_sync ~= nil
                and state.dispatcher_actions.pb_patch_sync.event == "PBPatchSync",
                "patch-sync: Dispatcher action registered on menu init")
            check(fm_order.tools[1] == "pb_patch_sync" and fm_order.tools[2] == "----------------------------",
                "patch-sync: FileManager tools order inserts before separator")
            check(reader_order.tools[1] == "pb_patch_sync" and reader_order.tools[2] == "----------------------------",
                "patch-sync: Reader tools order inserts before separator")
            check(fm_menu.menu_items.pb_patch_sync ~= nil and reader_menu.menu_items.pb_patch_sync ~= nil,
                "patch-sync: menu item populated on both menus")
        end

        -- 16c-16g. Filesystem sync tests in temp dir
        local tmp_dir = mocks.makeTempDir("patch_sync")
        local ok_sync, err_sync = pcall(function()
            local pdir = tmp_dir .. "/patches"
            assert(require("libs/libkoreader-lfs").mkdir(pdir))

            -- 16c. Happy path: up-to-date skip, same-size SHA-1 update, .disabled/.old in-place update,
            -- new install, removed confirm/cancel, Wi-Fi off BEFORE ConfirmBox, non-patch files untouched
            do
                local same_src = "local a = 1\n"
                local old_same_size = "local b = 1\n"
                local new_same_size = "local b = 2\n"
                local dis_old = "local c = 1\n"
                local dis_new = "local c = 200\n"
                local old_ext_old = "local d = 1\n"
                local old_ext_new = "local d = 300\n"
                local fresh_src = "local e = 5\n"

                writeFile(pdir .. "/2-same.lua", same_src)
                writeFile(pdir .. "/2-samesize.lua", old_same_size)
                writeFile(pdir .. "/2-dis.lua.disabled", dis_old)
                writeFile(pdir .. "/2-oldext.lua.old", old_ext_old)
                writeFile(pdir .. "/2-removed.lua", "local r = 1\n")
                writeFile(pdir .. "/2-removed-dis.lua.disabled", "local r = 2\n")
                writeFile(pdir .. "/.patches_disabled", "")
                writeFile(pdir .. "/notes.txt", "keep me")

                local responses = {
                    [MANIFEST_URL] = {
                        body = makeManifestJson({
                            { name = "README.md", content = "# ignore" },
                            { type = "dir", name = "tests", size = 0, sha = "0000", download_url = "" },
                            { name = "2-same.lua", content = same_src },
                            { name = "2-samesize.lua", content = new_same_size },
                            { name = "2-dis.lua", content = dis_new },
                            { name = "2-oldext.lua", content = old_ext_new },
                            { name = "2-new.lua", content = fresh_src },
                        }),
                    },
                    ["https://raw.example/2-same.lua"] = { body = same_src },
                    ["https://raw.example/2-samesize.lua"] = { body = new_same_size },
                    ["https://raw.example/2-dis.lua"] = { body = dis_new },
                    ["https://raw.example/2-oldext.lua"] = { body = old_ext_new },
                    ["https://raw.example/2-new.lua"] = { body = fresh_src },
                }

                local state = mocks.reset({
                    wifi_on = false,
                    wifi_connected = false,
                    route_ready_after = 3,
                    patches_dir = pdir,
                    real_fs_dir = tmp_dir,
                    http_responses = responses,
                })
                mocks.loadPatch("2-pb-patch-sync.lua")
                local reader_menu = require("apps/reader/modules/readermenu"):new{ menu_items = {} }
                reader_menu:setUpdateItemTable()

                check(reader_menu:onPBPatchSync() == true, "patch-sync: Dispatcher handler returns true")
                check(#state.shown_widgets == 1 and state.shown_widgets[1].text == "Syncing user patches..."
                    and #state.http_requests == 0,
                    "patch-sync: shows status banner and defers via tickAfterNext")

                mocks.advanceTime(0)

                -- Wi-Fi lifecycle: connected with route wait and powered OFF before ConfirmBox
                check(hasInkviewCall(state, "WiFiPower", 1)
                    and hasExecCall(state, "/ebrmain/bin/netagent net on </dev/null >/dev/null 2>&1 &", true)
                    and hasInkviewCall(state, "NetConnect")
                    and state.is_connected_calls == 3,
                    "patch-sync: enables Wi-Fi and waits for PocketBook route/res_init")
                check(hasExecCall(state, "/ebrmain/bin/netagent net off >/dev/null 2>&1", true)
                    and hasInkviewCall(state, "WiFiPower", 0)
                    and not hasInkviewCall(state, "NetDisconnect")
                    and state.wifi_connected == false,
                    "patch-sync: powers Wi-Fi off before showing removal confirmation")

                -- File sync results
                check(not requestedUrl(state, "https://raw.example/2-same.lua"),
                    "patch-sync: skips downloading up-to-date patch (size + SHA-1 match)")
                check(readFile(pdir .. "/2-samesize.lua") == new_same_size,
                    "patch-sync: detects and updates same-size edited patch via Git blob SHA-1")
                check(readFile(pdir .. "/2-dis.lua.disabled") == dis_new and readFile(pdir .. "/2-dis.lua") == nil,
                    "patch-sync: updates .disabled patch in place while keeping it disabled")
                check(readFile(pdir .. "/2-oldext.lua.old") == old_ext_new and readFile(pdir .. "/2-oldext.lua") == nil,
                    "patch-sync: updates .old patch in place while keeping it disabled")
                check(readFile(pdir .. "/2-new.lua") == fresh_src,
                    "patch-sync: installs new repo patch as active .lua")
                check(state.counts.fsync_file == 4 and state.counts.fsync_dir == 4,
                    "patch-sync: atomically writes each updated/installed patch with fsync")

                -- ConfirmBox for removed patches; cancel first, then test confirm
                local cbox = state.shown_widgets[#state.shown_widgets]
                check(cbox and cbox._is_confirmbox
                    and cbox.text:find("2-removed.lua", 1, true) ~= nil
                    and cbox.text:find("2-removed-dis.lua.disabled", 1, true) ~= nil
                    and cbox.text:find("notes.txt", 1, true) == nil
                    and cbox.text:find(".patches_disabled", 1, true) == nil,
                    "patch-sync: prompts to delete removed active and disabled patches while ignoring non-patch files")

                cbox.cancel_callback()
                check(readFile(pdir .. "/2-removed.lua") ~= nil and readFile(pdir .. "/2-removed-dis.lua.disabled") ~= nil,
                    "patch-sync: canceling deletion keeps removed patches")
                check(#state.restart_prompts == 1
                    and state.restart_prompts[1].text:find("Installed: 2-new.lua", 1, true) ~= nil
                    and state.restart_prompts[1].text:find("Updated:", 1, true) ~= nil,
                    "patch-sync: prompts for restart after installs/updates even if deletion canceled")

                -- Re-run and confirm deletion
                state.restart_prompts = {}
                state.shown_widgets = {}
                state.http_requests = {}
                state.counts.fsync_dir = 0
                reader_menu:onPBPatchSync()
                mocks.advanceTime(0)
                local cbox2 = state.shown_widgets[#state.shown_widgets]
                check(cbox2 and cbox2._is_confirmbox, "patch-sync: prompts again for still-present removed patches")
                cbox2.ok_callback()
                check(readFile(pdir .. "/2-removed.lua") == nil
                    and readFile(pdir .. "/2-removed-dis.lua.disabled") == nil
                    and readFile(pdir .. "/.patches_disabled") == ""
                    and readFile(pdir .. "/notes.txt") == "keep me",
                    "patch-sync: confirming deletion removes only removed patches")
                check(state.counts.fsync_dir == 1 and #state.restart_prompts == 1
                    and state.restart_prompts[1].text:find("Deleted: 2-removed-dis.lua.disabled, 2-removed.lua", 1, true) ~= nil,
                    "patch-sync: fsyncs directory and asks for restart after deleting removed patches")

                -- Third run: everything up to date
                state.restart_prompts = {}
                state.shown_widgets = {}
                reader_menu:onPBPatchSync()
                mocks.advanceTime(0)
                check(#state.restart_prompts == 0
                    and state.shown_widgets[#state.shown_widgets].text == "Patches are up to date",
                    "patch-sync: shows up-to-date toast with no restart prompt when clean")
            end

            -- 16d. Integrity checks: bad SHA-1 and invalid Lua syntax do not overwrite local files
            do
                local orig_a = "local ok_a = 1\n"
                local orig_b = "local ok_b = 1\n"
                local bad_syntax = "local broken = (\n"
                writeFile(pdir .. "/2-same.lua", orig_a)
                writeFile(pdir .. "/2-samesize.lua", orig_b)

                local state = mocks.reset({
                    wifi_on = true,
                    wifi_connected = true,
                    patches_dir = pdir,
                    real_fs_dir = tmp_dir,
                    http_responses = {
                        [MANIFEST_URL] = {
                            body = makeManifestJson({
                                { name = "2-same.lua", size = 99, sha = "deadbeef", download_url = "https://raw.example/badsha" },
                                { name = "2-samesize.lua", content = bad_syntax, download_url = "https://raw.example/badsyn" },
                                { name = "2-dis.lua", content = readFile(pdir .. "/2-dis.lua.disabled") },
                                { name = "2-oldext.lua", content = readFile(pdir .. "/2-oldext.lua.old") },
                                { name = "2-new.lua", content = readFile(pdir .. "/2-new.lua") },
                            }),
                        },
                        ["https://raw.example/badsha"] = { body = "local tampered = 1\n" },
                        ["https://raw.example/badsyn"] = { body = bad_syntax },
                    },
                })
                mocks.loadPatch("2-pb-patch-sync.lua")
                local reader_menu = require("apps/reader/modules/readermenu"):new{ menu_items = {} }
                reader_menu:setUpdateItemTable()
                reader_menu:onPBPatchSync()
                mocks.advanceTime(0)

                check(readFile(pdir .. "/2-same.lua") == orig_a and readFile(pdir .. "/2-samesize.lua") == orig_b,
                    "patch-sync: rejects SHA-1 mismatch and Lua syntax errors without overwriting local files")
                check(#state.restart_prompts == 0
                    and state.shown_widgets[#state.shown_widgets].text:find("Failed: 2-same.lua, 2-samesize.lua", 1, true) ~= nil,
                    "patch-sync: reports failed downloads and skips restart prompt when nothing succeeded")
                check(state.wifi_disable_calls == 1,
                    "patch-sync: silently updates NetworkMgr state when Wi-Fi was already connected")
            end

            -- 16e. Safety guard: empty repo response aborts without prompting to delete local patches
            do
                local state = mocks.reset({
                    wifi_on = true,
                    wifi_connected = true,
                    patches_dir = pdir,
                    real_fs_dir = tmp_dir,
                    http_responses = {
                        [MANIFEST_URL] = { body = "[]" },
                    },
                })
                mocks.loadPatch("2-pb-patch-sync.lua")
                local reader_menu = require("apps/reader/modules/readermenu"):new{ menu_items = {} }
                reader_menu:setUpdateItemTable()
                reader_menu:onPBPatchSync()
                mocks.advanceTime(0)

                local last_w = state.shown_widgets[#state.shown_widgets]
                check(last_w and not last_w._is_confirmbox
                    and last_w.text:find("No patches found in repository", 1, true) ~= nil,
                    "patch-sync: empty repo listing aborts safely without delete prompt")
            end

            -- 16f. Wi-Fi connect failure shows toast and powers Wi-Fi off
            do
                local state = mocks.reset({
                    wifi_on = false,
                    wifi_connected = false,
                    net_connect_ret = -1,
                    patches_dir = pdir,
                    real_fs_dir = tmp_dir,
                })
                mocks.loadPatch("2-pb-patch-sync.lua")
                local reader_menu = require("apps/reader/modules/readermenu"):new{ menu_items = {} }
                reader_menu:setUpdateItemTable()
                reader_menu:onPBPatchSync()
                mocks.advanceTime(0)

                check(#state.http_requests == 0
                    and hasExecCall(state, "/ebrmain/bin/netagent net off >/dev/null 2>&1", true)
                    and hasInkviewCall(state, "WiFiPower", 0)
                    and state.shown_widgets[#state.shown_widgets].text == "Failed to connect to Wi-Fi",
                    "patch-sync: Wi-Fi connect failure powers radio off and shows failure toast")
            end

            -- 16g. disableWifi error still closes status_msg and restores NetworkMgr.turnOffWifi
            do
                local state = mocks.reset({
                    wifi_on = true,
                    wifi_connected = true,
                    patches_dir = pdir,
                    real_fs_dir = tmp_dir,
                    http_responses = {
                        [MANIFEST_URL] = { body = makeManifestJson({}) },
                    },
                })
                mocks.loadPatch("2-pb-patch-sync.lua")
                local reader_menu = require("apps/reader/modules/readermenu"):new{ menu_items = {} }
                reader_menu:setUpdateItemTable()
                reader_menu:onPBPatchSync()
                local status_msg = state.shown_widgets[1]
                local nm = require("ui/network/manager")
                local orig_turn_off = nm.turnOffWifi
                nm.disableWifi = function() error("boom") end
                local ok_throw = pcall(mocks.advanceTime, 0)
                check(not ok_throw and nm.turnOffWifi == orig_turn_off
                    and status_msg ~= nil and state.closed_widgets[1] == status_msg,
                    "patch-sync: closes status_msg and restores turnOffWifi even if disableWifi raises")
            end
        end)
        mocks.removeDirRecursive(tmp_dir)
        if not ok_sync then
            error(err_sync, 0)
        end
    end

    -- 17. 2-auto-kerning-by-script.lua
    do
        local function makeMockEnv(opts)
            mocks.reset()
            local ReaderFont = require("apps/reader/modules/readerfont")
            local chained_called = 0
            local chained_ret = opts.chained_ret
            if opts.with_orig_handler then
                ReaderFont.onPreRenderDocument = function(_, cfg)
                    chained_called = chained_called + 1
                    return chained_ret
                end
            end
            mocks.loadPatch("2-auto-kerning-by-script.lua")

            local xp_calls = 0
            local xp_seen = {}
            local kerning_calls = {}
            local nodes = opts.nodes or {}
            local doc = {
                getTextFromXPointer = function(_, xp)
                    xp_calls = xp_calls + 1
                    xp_seen[xp] = true
                    return nodes[xp]
                end,
                setFontKerning = function(_, mode)
                    table.insert(kerning_calls, mode)
                end,
                getProps = function()
                    return opts.props or {}
                end,
            }
            local rf = {
                configurable = { font_kerning = opts.default_kerning or 3 },
                ui = { document = doc },
            }
            local saved = opts.saved_kerning
            local config = {
                readSetting = function(_, k)
                    if k == "copt_font_kerning" then
                        return saved
                    end
                    return nil
                end,
            }
            local ret = ReaderFont.onPreRenderDocument(rf, config)
            return {
                kerning = rf.configurable.font_kerning,
                kerning_calls = kerning_calls,
                xp_calls = xp_calls,
                xp_seen = xp_seen,
                ret = ret,
                chained_called = chained_called,
            }
        end

        local ru_text = string.rep("Привет мир ", 30)
        local en_text = string.rep("Hello world ", 30)

        -- 17a. Russian FB2 -> Good (2)
        local r = makeMockEnv({
            default_kerning = 3,
            nodes = {
                ["/FictionBook/body/section[1]/p[1]"] = ru_text,
            },
        })
        check(r.kerning == 2 and #r.kerning_calls == 1 and r.kerning_calls[1] == 2 and r.ret == nil,
            "auto-kerning: Russian FB2 sets Good (2) and does not consume event")

        -- 17b. Minor English words stay Good; skipped chars (guillemets, NBSP, em-dash, x/div, CJK punct, combining stress) do not tip balance
        local r_mixed = makeMockEnv({
            default_kerning = 3,
            nodes = {
                ["/FictionBook/body/section[1]/p[1]"] = "Привет мир OK",
            },
        })
        check(r_mixed.kerning == 2, "auto-kerning: Russian FB2 with minor English words stays Good (2)")

        local r_skip = makeMockEnv({
            default_kerning = 3,
            nodes = {
                ["/body/DocFragment[1]/body/p[1]"] = "\194\171\194\160\226\128\148\194\187 \195\151 \195\183 \227\128\130\227\128\131 А\204\129",
            },
        })
        check(r_skip.kerning == 2,
            "auto-kerning: guillemets, NBSP, em-dash, x/div, CJK punct, and combining stress mark are skipped")

        -- 17c. Part->Chapter FB2 with English epigraph chapter (>200 letters) and 2 Russian chapters -> Good (2)
        -- Also verifies direct part numeral <p>I</p> on section[1] does not block descent into nested chapters.
        local r_nested = makeMockEnv({
            default_kerning = 3,
            nodes = {
                ["/FictionBook/body/section[1]/p[1]"] = "I",
                ["/FictionBook/body/section[1]/section[1]/p[1]"] = string.rep("English epigraph text ", 30),
                ["/FictionBook/body/section[1]/section[2]/p[1]"] = ru_text,
                ["/FictionBook/body/section[1]/section[3]/p[1]"] = ru_text,
            },
        })
        check(r_nested.kerning == 2,
            "auto-kerning: nested FB2 descends past part numeral and caps English epigraph chapter")

        -- 17d. Russian EPUB with bodyless cover, 650-letter English copyright (uncapped > 540 RU), and Russian chapters -> Good (2)
        -- Verifies paragraph-first probing avoids extracting full DocFragment[f]/body nodes.
        local r_epub_ru = makeMockEnv({
            default_kerning = 3,
            nodes = {
                ["/body/DocFragment[1]"] = "",
                ["/body/DocFragment[2]/body/p[1]"] = string.rep("Copyright all rights reserved ", 25),
                ["/body/DocFragment[3]/body/p[1]"] = ru_text,
                ["/body/DocFragment[4]/body/p[1]"] = ru_text,
            },
        })
        check(r_epub_ru.kerning == 2 and not r_epub_ru.xp_seen["/body/DocFragment[2]/body"],
            "auto-kerning: Russian EPUB skips bodyless fragment, probes paragraphs first, and caps copyright fragment")

        -- 17e. English EPUB with 665-letter Russian epigraph (uncapped > 600 EN) and English chapters -> Best (3)
        local r_epub_en = makeMockEnv({
            default_kerning = 2,
            nodes = {
                ["/body/DocFragment[1]/body/p[1]"] = string.rep("Русский эпиграф текст ", 35),
                ["/body/DocFragment[2]/body/p[1]"] = en_text,
                ["/body/DocFragment[3]/body/p[1]"] = en_text,
            },
        })
        check(r_epub_en.kerning == 3 and #r_epub_en.kerning_calls == 1 and r_epub_en.kerning_calls[1] == 3,
            "auto-kerning: English EPUB caps Russian epigraph so English chapters win")

        -- 17f. Discriminating non-Cyrillic script checks (paired with smaller Cyrillic prefix so dropping count flips 3 -> 2)
        for _, sample in ipairs({
            { name = "Short English", text = "АА Short English article." },
            { name = "Arabic", text = "ААААА مرحبا بالعالم" },
            { name = "CJK", text = "ААА これは日本語です" },
            { name = "Hiragana U+3040 boundary", text = "А \227\129\128\227\129\129" },
            { name = "Accented Latin", text = "АА caf\195\169" },
            { name = "Exact tie", text = "АА ab" },
            { name = "Empty", text = "" },
        }) do
            local r_other = makeMockEnv({
                default_kerning = 2,
                nodes = {
                    ["/body/DocFragment[1]/body"] = sample.text,
                },
            })
            check(r_other.kerning == 3, "auto-kerning: " .. sample.name .. " sets Best (3)")
        end

        -- 17g. Cyrillic Supplement (U+0500), truncated 2-/3-byte UTF-8, and 4-byte emoji
        for _, sample in ipairs({
            { name = "Cyrillic Supplement U+0500", text = "\212\128" },
            { name = "Truncated 3-byte UTF-8 and emoji", text = "А \240\159\152\128 \224\160" },
            { name = "Truncated 2-byte UTF-8", text = "А \208" },
        }) do
            local r_cyr = makeMockEnv({
                default_kerning = 3,
                nodes = {
                    ["/body/DocFragment[1]/body/p[1]"] = sample.text,
                },
            })
            check(r_cyr.kerning == 2, "auto-kerning: " .. sample.name .. " stays Good (2)")
        end

        -- 17h. FB2 poetry section fallback, HTML/MOBI fallback, flat TXT fallback, and getProps fallback
        local r_poem = makeMockEnv({
            default_kerning = 3,
            nodes = {
                ["/FictionBook/body/section[1]"] = ru_text,
            },
        })
        check(r_poem.kerning == 2, "auto-kerning: FB2 poetry-only section fallback detects Cyrillic")

        local r_html = makeMockEnv({
            default_kerning = 3,
            nodes = {
                ["/html/body"] = ru_text,
            },
        })
        check(r_html.kerning == 2, "auto-kerning: div-wrapped /html/body fallback detects Cyrillic")

        local r_txt = makeMockEnv({
            default_kerning = 3,
            nodes = {
                ["/FictionBook/body/p[1]"] = ru_text,
            },
        })
        check(r_txt.kerning == 2, "auto-kerning: flat /FictionBook/body/p[1] TXT fallback detects Cyrillic")

        local r_props_ru = makeMockEnv({
            default_kerning = 3,
            props = { title = "Война и мир" },
        })
        check(r_props_ru.kerning == 2, "auto-kerning: empty DOM falls back to Cyrillic title metadata")

        local r_props_empty = makeMockEnv({
            default_kerning = 2,
            props = {},
        })
        check(r_props_empty.kerning == 3, "auto-kerning: empty DOM and empty metadata defaults to Best (3)")

        -- 17i. Saved copt_font_kerning skips detection completely (including 0 = Off and manual override)
        for _, saved_val in ipairs({ 0, 3 }) do
            local r_saved = makeMockEnv({
                default_kerning = saved_val,
                saved_kerning = saved_val,
                nodes = {
                    ["/FictionBook/body/section[1]/p[1]"] = ru_text,
                },
            })
            check(r_saved.kerning == saved_val and r_saved.xp_calls == 0 and #r_saved.kerning_calls == 0,
                "auto-kerning: saved copt_font_kerning=" .. saved_val .. " skips DOM probing")
        end

        -- 17j. Matching default skips redundant setFontKerning; existing onPreRenderDocument is chained
        local r_noop = makeMockEnv({
            default_kerning = 2,
            with_orig_handler = true,
            chained_ret = false,
            nodes = {
                ["/FictionBook/body/section[1]/p[1]"] = ru_text,
            },
        })
        check(r_noop.kerning == 2 and #r_noop.kerning_calls == 0
            and r_noop.chained_called == 1 and r_noop.ret == false,
            "auto-kerning: skips redundant setFontKerning and chains previous handler")
    end

    print(string.format("[PASS] test_patches: %d assertions passed across all 15 patches", passed))
end

return M
