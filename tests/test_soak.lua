local src = debug.getinfo(1, "S").source or ""
if src:sub(1, 1) == "@" then src = src:sub(2) end
local repo_root = src:match("^(.*)/tests/test_soak%.lua$")
if not repo_root or repo_root == "" then
    repo_root = (src == "test_soak.lua" or src == "./test_soak.lua") and ".." or "."
end
if not package.loaded["tests.mocks"] then
    package.path = repo_root .. "/?.lua;" .. repo_root .. "/tests/?.lua;" .. package.path
end

local ffi = require("ffi")
local mocks = require("tests.mocks")

local M = {}

local PATCH_FILES = {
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

local function clearMockLogs(state)
    state.painted_texts = {}
    state.painted_pbs = {}
    state.logs = {}
    state.inkview_calls = {}
    state.dirty_calls = {}
    state.opened_links = {}
    state.saved_settings = {}
    state.shown_widgets = {}
    state.closed_widgets = {}
    state.events_handled = {}
    state.margin_calls = {}
    state.exec_calls = {}
    state.fm_open_calls = {}
    state.reader_show_calls = {}
    state.sleep_durations = {}
end

local function gcAndMemKB()
    if jit then
        jit.flush()
    end
    collectgarbage("collect")
    collectgarbage("collect")
    return collectgarbage("count")
end

function M.run(cycles)
    cycles = cycles or 200
    if type(cycles) ~= "number" or cycles < 20 or math.floor(cycles) ~= cycles then
        error("SOAK FAIL: cycles must be an integer >= 20, got " .. tostring(cycles), 2)
    end

    local function check(cond, msg)
        if not cond then
            error("SOAK FAIL: " .. msg, 2)
        end
    end

    local warmup = math.min(30, math.max(10, math.floor(cycles / 5)))
    local half = math.floor(cycles / 2)
    local turns_per_book = 10

    local t_start = os.clock()

    local soak_tmp_dir = mocks.makeTempDir()
    local ok_soak, err_soak = pcall(function()
    local state = mocks.reset({
        data_dir = soak_tmp_dir,
        bpp = 3,
        w = 260,
        h = 260,
        use_viewport = false,
        scale_factor = 2,
        wifi_on = false,
        wifi_connected = false,
        initial_settings = {
            custom_header = {
                enabled = true,
                items = {
                    "title",
                    "author",
                    "spacer",
                    "mem_usage",
                    "frontlight",
                    "battery",
                    "wifi",
                    "time",
                    "page_progress",
                    "percentage",
                },
                show_progress_bar = true,
                progress_bar_height = 4,
                chapter_markers = "main",
                title_max_width = 30,
            },
        },
    })

    for _, patch in ipairs(PATCH_FILES) do
        mocks.loadPatch(patch)
    end
    mocks.triggerPluginPatch("coverbrowser")

    local Device = require("device")
    local Screen = Device.screen
    local powerd = Device:getPowerDevice()
    local UIManager = require("ui/uimanager")
    local Event = require("ui/event")
    local ReaderView = require("apps/reader/modules/readerview")
    local ReaderMenu = require("apps/reader/modules/readermenu")
    local FileManagerMenu = require("apps/filemanager/filemanagermenu")
    local FileManager = require("apps/filemanager/filemanager")
    local filemanagerutil = require("apps/filemanager/filemanagerutil")
    local ReaderFont = require("apps/reader/modules/readerfont")
    local ReaderHighlight = require("apps/reader/modules/readerhighlight")
    local ReaderUserHyph = require("apps/reader/modules/readeruserhyph")
    local CreDocument = require("document/credocument")
    local ReaderDogear = require("apps/reader/modules/readerdogear")
    local ListMenu = require("listmenu")
    local menu_order = require("ui/elements/reader_menu_order")
    local fm_menu_order = require("ui/elements/filemanager_menu_order")
    state.files[soak_tmp_dir .. "/bin/fbc"] = "file"
    state.files[soak_tmp_dir .. "/bin/fbc.yaml"] = "file"

    -- Track every closed per-book object with weak keys + immediate boolean values
    -- so entries stay alive iff the object itself is still referenced.
    local weak_refs = setmetatable({}, { __mode = "kv" })

    local function runBookCycle(i)
        local toc = {
            { depth = 1, page = 1 },
            { depth = 1, page = 10 },
            { depth = 1, page = 25 },
            { depth = 1, page = 50 },
        }
        local doc = {
            getPageCount = function() return 100 end,
            getToc = function()
                state.counts.get_toc = state.counts.get_toc + 1
                return toc
            end,
            getPageMargins = function() return { left = 12, right = 12 } end,
        }
        local view = ReaderView:new{
            state = { page = 1 },
            dialog = {},
            document = doc,
            ui = {
                dialog = nil,
                doc_props = {
                    display_title = "Book " .. i .. " Кириллица Title",
                    authors = "Author One\nAuthor Two\nAuthor Three",
                },
                doc_settings = { data = { doc_pages = 100 } },
                document = doc,
                toc = {
                    toc = nil,
                    fillToc = function(self)
                        state.counts.get_toc = state.counts.get_toc + 1
                        self.toc = toc
                    end,
                    getChapterPagesDone = function(_, p) return (p - 1) % 10 end,
                    getChapterPageCount = function() return 10 end,
                    getChapterPagesLeft = function(_, p) return 10 - ((p - 1) % 10) end,
                    getTocTitleByPage = function(_, p) return "Chapter " .. math.ceil(p / 10) end,
                },
                view = {
                    footer = { pageno = 1, pages = 100, percent_finished = 0.01 },
                },
            },
        }
        view.ui.dialog = view.dialog

        local menu = ReaderMenu:new{ menu_items = {}, view = view, ui = view.ui }
        local fm_menu = FileManagerMenu:new{ menu_items = {} }
        local hl = {
            _highlight_buttons = {},
            onClose = function() end,
        }
        function hl:addToHighlightDialog(k, fn)
            self._highlight_buttons[k] = fn
        end
        local hyph_inst = {
            isAvailable = ReaderUserHyph.isAvailable,
            getDictionaryPath = ReaderUserHyph.getDictionaryPath,
            loadDictionary = ReaderUserHyph.loadDictionary,
            ui = {
                handleEvent = function(_, ev)
                    table.insert(state.events_handled, ev)
                end,
            },
        }
        local mode_cycle = i % 3
        local kerning_doc = {
            getTextFromXPointer = function(_, xp)
                if mode_cycle == 0 and xp == "/FictionBook/body/section[1]/p[1]" then
                    return "Привет мир, это тест автокернинга для кириллицы."
                elseif mode_cycle == 1 and xp == "/body/DocFragment[1]/body" then
                    return "Hello world, this is an English EPUB sample."
                end
                return nil
            end,
            setFontKerning = function() end,
            getProps = function() return {} end,
        }
        local book_config = {
            readSetting = function(_, k)
                if k == "copt_font_kerning" and mode_cycle == 2 then
                    return 2
                end
                return nil
            end,
        }
        local rf = {
            configurable = {
                font_size = 20 + ((i - 1) % 5),
                font_kerning = 3,
            },
            ui = { document = kerning_doc },
        }

        weak_refs[doc] = true
        weak_refs[toc] = true
        weak_refs[view] = true
        weak_refs[menu] = true
        weak_refs[fm_menu] = true
        weak_refs[hl] = true
        weak_refs[hyph_inst] = true
        weak_refs[kerning_doc] = true
        weak_refs[book_config] = true
        weak_refs[rf] = true

        local listener_idx = #state.listeners + 1
        state.listeners[listener_idx] = view

        local cre_doc = CreDocument:new{ _header_height = 0 }
        local dogear = ReaderDogear:new{
            ui = { rolling = true, document = cre_doc },
            view = { view_mode = "page" },
        }
        weak_refs[cre_doc] = true
        weak_refs[dogear] = true

        menu:setUpdateItemTable()
        fm_menu:setUpdateItemTable()
        cre_doc:setPageMargins(12, 10, 12, 10)
        dogear:updateDogearOffset()

        -- Page turns exercising header text caching, progress bar, chapter markers, and mem_usage
        for turn = 1, turns_per_book do
            local p = ((i * 7 + turn) % 100) + 1
            view.state.page = p
            view.ui.view.footer.pageno = p
            view.ui.view.footer.percent_finished = p / 100
            view:paintTo(nil, 0, 0)
        end

        -- Global font size load and auto-save, plus first-open kerning detection
        ReaderFont.onReadSettings(rf, {})
        ReaderFont.onPreRenderDocument(rf, book_config)
        ReaderFont.onSetFontSize(rf, 20 + (i % 5))

        -- Sticky-keys filter: normal press -> rapid duplicate + repeat + release -> touch bypass
        Device.input:runAdjustHooks({ type = 1, code = -25, value = 1 })
        mocks.advanceTime(0.1)
        Device.input:runAdjustHooks({ type = 1, code = -25, value = 1 })
        Device.input:runAdjustHooks({ type = 1, code = -25, value = 2 })
        Device.input:runAdjustHooks({ type = 1, code = -25, value = 0 })
        Device.input:runAdjustHooks({ type = 1, code = 0x14a, value = 1 })

        -- Highlight open URL
        ReaderHighlight.init(hl)
        hl.selected_text = { text = "example.com/page-" .. i .. "." }
        hl._highlight_buttons["08_open_url"](hl).callback()

        -- Hyphenation reload
        ReaderUserHyph.loadUserDictionary(hyph_inst, (i % 2) == 0)

        -- Frontlight poll + periodic autostandby wake burst + battery charging broadcast events
        state.inkview_state.fl_enabled = i % 2
        Device.input:waitEvent(state.now_us, nil)
        if i % 10 == 5 then
            state.wait_event_handler = function()
                state.boot_offset_us = state.boot_offset_us + 5000000
                return nil
            end
            Device.input:waitEvent(state.now_us, nil)
            state.wait_event_handler = nil
            mocks.advanceTime(2.0)
        end
        state.battery.charging = (i % 2) == 0
        UIManager:broadcastEvent(Event:new(state.battery.charging and "Charging" or "NotCharging"))

        -- Exercise 2-fb2-to-epub.lua dialog row check and periodic conversion + Send-to-PocketBook sync
        local fb2_row_fn = FileManager.file_dialog_added_buttons[1]
        fb2_row_fn("/tmp/book_" .. i .. ".fb2", true)
        fb2_row_fn("/tmp/book_" .. i .. ".fb2.zip", true)
        fb2_row_fn("/tmp/book_" .. i .. ".epub", true)
        fb2_row_fn("/tmp/dir_" .. i .. ".fb2", false)
        if i % 20 == 0 then
            fm_menu:onPBSendToPocketBookSync()
            mocks.advanceTime(2.0)

            local fm_refreshes = 0
            local fm_dialog = {}
            local fm_inst = {
                file_chooser = { file_dialog = fm_dialog },
                onRefresh = function() fm_refreshes = fm_refreshes + 1 end,
            }
            FileManager.instance = fm_inst
            weak_refs[fm_dialog] = true
            weak_refs[fm_inst] = true
            local fb2_path = "/tmp/soak_" .. i .. ".fb2"
            local epub_path = "/tmp/soak_" .. i .. ".epub"
            state.exec_handler = function()
                state.files[epub_path] = "file"
                return 0
            end
            fb2_row_fn(fb2_path, true)[1].callback()
            mocks.advanceTime(2.0)
            check(fm_refreshes == 1 and state.standby_prevent_count == 0,
                "soak expected FileManager refresh and balanced standby after EPUB conversion")
            state.files[epub_path] = nil
            state.exec_handler = nil
            FileManager.instance = nil

            local soak_zip = soak_tmp_dir .. "/soak_sub_" .. i .. ".fb2.zip"
            local sf = assert(io.open(soak_zip, "wb"))
            sf:write("ORIG")
            sf:close()
            state.archives[soak_zip] = {
                { path = "book.fb2", mode = "file", data = '<?xml version="1.0"?><FictionBook><body><section><p>***</p></section></body></FictionBook>' },
            }
            local sub_ui = {
                document = { file = soak_zip, is_fb2 = true },
                reloadDocument = function(_, after_close, _, after_open)
                    if after_close then after_close() end
                    if after_open then after_open() end
                end,
            }
            local saved_hl_ui = hl.ui
            hl.ui = sub_ui
            hl.selected_text = { text = "***" }
            local sub_btn = hl._highlight_buttons["09_fb2_mark_subtitle"](hl)
            check(sub_btn.show_in_highlight_dialog_func() == true, "soak expected subtitle highlight button")
            local saved_rename = os.rename
            os.rename = function(src, dst)
                if state.archives[src] then
                    state.archives[dst] = state.archives[src]
                    state.archives[src] = nil
                end
                return saved_rename(src, dst)
            end
            sub_btn.callback()
            local dlg = state.shown_widgets[#state.shown_widgets]
            for _, row in ipairs(dlg.buttons) do
                for _, b in ipairs(row) do
                    if b.text == "Convert" then
                        b.callback()
                    end
                end
            end
            os.rename = saved_rename
            mocks.advanceTime(2.0)
            check(state.archives[soak_zip][1].data:find("<subtitle>***</subtitle>", 1, true) ~= nil,
                "soak expected subtitle conversion")
            state.archives[soak_zip] = nil
            os.remove(soak_zip)
            hl.ui = saved_hl_ui

            local soak_fb2 = soak_tmp_dir .. "/soak_pretty_" .. i .. ".fb2"
            local pf = assert(io.open(soak_fb2, "wb"))
            pf:write('<?xml version="1.0" encoding="utf-8"?><FictionBook><body><section><p>- "O\'Brian" - сказал он...</p></section></body></FictionBook>')
            pf:close()
            local saved_menu_ui = menu.ui
            menu.ui = {
                document = { file = soak_fb2, is_fb2 = true },
                reloadDocument = function(_, after_close, _, after_open)
                    if after_close then after_close() end
                    if after_open then after_open() end
                end,
            }
            menu.menu_items["fb2_prettify"].callback()
            local cbox = state.shown_widgets[#state.shown_widgets]
            check(cbox and cbox._is_confirmbox and type(cbox.ok_callback) == "function",
                "soak expected ConfirmBox for Prettify FB2")
            cbox.ok_callback()
            mocks.advanceTime(2.0)
            local rf_pretty = assert(io.open(soak_fb2, "rb"))
            local pretty_out = rf_pretty:read("*a")
            rf_pretty:close()
            check(pretty_out:find("\226\128\148\194\160\194\171O\226\128\153Brian\194\187\194\160\226\128\148 сказал он\226\128\166", 1, true) ~= nil,
                "soak expected Prettify FB2 output")
            os.remove(soak_fb2)
            menu.ui = saved_menu_ui
        end

        -- Exercise 2-pb-open-drm-native.lua EPUB archive scan, .acsm open, and onResume refresh
        local fm_inst = setmetatable({
            onRefresh = function() state.counts.fm_refresh = state.counts.fm_refresh + 1 end,
        }, { __index = FileManager })
        FileManager.instance = fm_inst
        weak_refs[fm_inst] = true
        local plain_epub = "/tmp/soak_plain_" .. i .. ".epub"
        local drm_epub = "/tmp/soak_drm_" .. i .. ".epub"
        state.archives[plain_epub] = { { path = "META-INF/container.xml", data = "<container/>" } }
        state.archives[drm_epub] = { { path = "META-INF/rights.xml", data = "<rights/>" } }
        filemanagerutil.openFile(fm_inst, plain_epub)
        filemanagerutil.openFile(fm_inst, drm_epub)
        filemanagerutil.openFile(fm_inst, "/tmp/soak_loan_" .. i .. ".acsm")
        fm_inst:onResume()
        state.archives[plain_epub] = nil
        state.archives[drm_epub] = nil
        FileManager.instance = nil

        -- Exercise 2-fm-unopened-filesize.lua ListMenuItem update cycle
        local lm_unopened = ListMenu._updateItemsBuildUI({
            entry = {
                is_file = true,
                path = "/tmp/book_" .. i .. ".epub",
                attr = { size = 1200000 + i * 1000 },
                mandatory = "2026-12-17",
                _pages_str = "",
            },
        })
        check(lm_unopened._wright_items[2].text ~= "", "soak expected unopened file size on line 2")
        lm_unopened:free()
        local lm_opened = ListMenu._updateItemsBuildUI({
            entry = {
                is_file = true,
                path = "/tmp/book_open_" .. i .. ".epub",
                attr = { size = 1200000 },
                mandatory = "2026-12-17",
                _pages_str = "Page 5 of 100",
            },
        })
        check(lm_opened._wright_items[2].text == "Page 5 of 100", "soak expected opened progress on line 2")
        lm_opened:free()
        weak_refs[lm_unopened] = true
        weak_refs[lm_opened] = true

        -- Color-ratio refresh: pure B&W partial + colored (>7.5%) full
        ffi.fill(Screen.full_bb.data, Screen.full_bb.stride * Screen.full_bb.h, 0xCC)
        Screen.panel_has_color = false
        Screen:refreshPartialImp(0, 0, 260, 260, false)

        mocks.setPixelRGB(Screen.full_bb, 0, 0, 220, 40, 20)
        mocks.setPixelRGB(Screen.full_bb, 32, 0, 220, 40, 20)
        mocks.setPixelRGB(Screen.full_bb, 64, 0, 220, 40, 20)
        mocks.setPixelRGB(Screen.full_bb, 96, 0, 220, 40, 20)
        mocks.setPixelRGB(Screen.full_bb, 128, 0, 220, 40, 20)
        mocks.setPixelRGB(Screen.full_bb, 160, 0, 220, 40, 20)
        Screen.panel_has_color = false
        Screen:refreshFullImp(0, 0, 260, 260, false)

        if i % 5 == 0 then
            state.boot_offset_us = state.boot_offset_us + 61000000
            Device.input:waitEvent(0, 0)
            mocks.advanceTime(0.01)
        end

        if i % 10 == 0 then
            powerd:beforeSuspend()
            powerd:afterResume()
        end

        -- Close book & clear per-cycle harness logs
        view:onCloseDocument()
        view:onCloseWidget()
        table.remove(state.listeners, listener_idx)
        clearMockLogs(state)
    end

    for i = 1, warmup do
        runBookCycle(i)
    end
    local warmup_kb = gcAndMemKB()

    for i = warmup + 1, warmup + half do
        runBookCycle(i)
    end
    local mid_kb = gcAndMemKB()

    for i = warmup + half + 1, warmup + cycles do
        runBookCycle(i)
    end
    local end_kb = gcAndMemKB()

    local retained = 0
    for _ in pairs(weak_refs) do
        retained = retained + 1
    end

    local steady_delta_kb = end_kb - mid_kb
    local net_text = state.counts.text_new - state.counts.text_free
    local net_pb = state.counts.pb_new - state.counts.pb_free
    local tasks_before_shutdown = #state.tasks

    check(retained == 0, string.format("retained %d closed book object(s) in weak table", retained))
    check(steady_delta_kb < 32,
        string.format("steady-state Lua heap grew %.2f KiB (warmup=%.2f, mid=%.2f, end=%.2f)",
            steady_delta_kb, warmup_kb, mid_kb, end_kb))
    check(net_text == 0, string.format("net live TextWidgets=%d (new=%d, free=%d)",
        net_text, state.counts.text_new, state.counts.text_free))
    check(net_pb == 0, string.format("net live ProgressWidgets=%d (new=%d, free=%d)",
        net_pb, state.counts.pb_new, state.counts.pb_free))
    check(state.counts.bb_copy == 0 and state.counts.bb_free == 0,
        string.format("unexpected Blitbuffer copy/free calls: copy=%d free=%d",
            state.counts.bb_copy, state.counts.bb_free))
    check(state.counts.archiver_open == state.counts.archiver_close,
        string.format("unbalanced archiver open/close calls: open=%d close=%d",
            state.counts.archiver_open, state.counts.archiver_close))
    check(state.counts.archiver_write_open == state.counts.archiver_write_close,
        string.format("unbalanced archiver write open/close calls: open=%d close=%d",
            state.counts.archiver_write_open, state.counts.archiver_write_close))
    check(tasks_before_shutdown == 0,
        string.format("expected 0 active poll timers before shutdown, got %d", tasks_before_shutdown))
    check(state.standby_prevent_count == 0,
        string.format("expected 0 active standby holds before shutdown, got %d", state.standby_prevent_count))
    check(#menu_order.setting == 3,
        string.format("expected 3 header entries in menu_order.setting, got %d", #menu_order.setting))
    check(#menu_order.tools == 5 and #fm_menu_order.tools == 4,
        string.format("expected 5/4 tools entries in reader/fm menu order, got %d/%d",
            #menu_order.tools, #fm_menu_order.tools))

    -- Shutdown cleanup check
    powerd:beforeSuspend()
    Screen:close()
    UIManager:quit()
    check(#state.tasks == 0, string.format("expected 0 active timers after beforeSuspend, got %d", #state.tasks))

    local elapsed_s = os.clock() - t_start
    local total_turns = cycles * turns_per_book
    print(string.format(
        "[PASS] test_soak: %d books (%d turns) | heap=%.2f->%.2f KiB (delta=%+.2f KiB) | retained=%d | live_widgets=%d | tasks=%d | %.3fs",
        cycles, total_turns, mid_kb, end_kb, steady_delta_kb, retained, net_text + net_pb, tasks_before_shutdown, elapsed_s
    ))
    end)
    mocks.removeDirRecursive(soak_tmp_dir)
    if not ok_soak then
        error(err_soak, 0)
    end
end

if arg and arg[0] and arg[0]:match("test_soak%.lua$") ~= nil then
    local cli_cycles
    if arg[1] ~= nil then
        cli_cycles = tonumber(arg[1])
        if not cli_cycles or cli_cycles < 20 or math.floor(cli_cycles) ~= cli_cycles then
            error("Usage: luajit tests/test_soak.lua [cycles>=20]", 0)
        end
    end
    M.run(cli_cycles)
end

return M
