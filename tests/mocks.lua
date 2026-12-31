local ffi = require("ffi")
local C = ffi.C

pcall(ffi.cdef, "static const int EV_KEY = 1;")
pcall(ffi.cdef, "void *malloc(size_t size); void free(void *ptr);")
pcall(ffi.cdef, "char *mkdtemp(char *tmpl); int mkdir(const char *path, unsigned int mode); int rmdir(const char *path);")

local M = {}

local function shellQuote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

function M.makeTempDir()
    local buf = ffi.new("char[?]", 32, "/tmp/kor_patch_test_XXXXXX")
    local res = C.mkdtemp(buf)
    if res == nil then
        error("mkdtemp failed: errno " .. tostring(ffi.errno()))
    end
    return ffi.string(res)
end

function M.removeDirRecursive(dir)
    if not dir or dir == "" or dir == "/" then
        return
    end
    local p = io.popen("ls -A -- " .. shellQuote(dir) .. " 2>/dev/null")
    if p then
        local entries = {}
        for name in p:lines() do
            table.insert(entries, name)
        end
        p:close()
        for _, name in ipairs(entries) do
            local full = dir .. "/" .. name
            if not os.remove(full) then
                M.removeDirRecursive(full)
            end
        end
    end
    C.rmdir(dir)
end

os.execute = function(cmd)
    if M.state then
        table.insert(M.state.exec_calls, cmd)
        if M.state.exec_handler then
            return M.state.exec_handler(cmd)
        end
    end
    return 0
end

local orig_io_open = io.open
io.open = function(path, mode)
    if path == "/etc/resolv.conf" and M.state then
        M.state.resolv_conf_reads = M.state.resolv_conf_reads + 1
        local rc = M.state.resolv_conf
        if type(rc) == "function" then
            rc = rc(M.state.resolv_conf_reads)
        end
        if not rc then
            return nil, "No such file or directory"
        end
        local data = rc
        return {
            lines = function()
                local pos = 1
                local len = #data
                return function()
                    if pos > len then
                        return nil
                    end
                    local nl = data:find("\n", pos, true)
                    if not nl then
                        local line = data:sub(pos)
                        pos = len + 1
                        return line
                    end
                    local line = data:sub(pos, nl - 1)
                    if line:sub(-1) == "\r" then
                        line = line:sub(1, -2)
                    end
                    pos = nl + 1
                    return line
                end
            end,
            read = function(_, fmt)
                if fmt == "*a" then
                    return data
                end
                return nil
            end,
            close = function() end,
        }
    end
    return orig_io_open(path, mode)
end

local function getRepoRoot()
    local src = debug.getinfo(1, "S").source or ""
    if src:sub(1, 1) == "@" then
        src = src:sub(2)
    end
    local dir = src:match("^(.*)/tests/mocks%.lua$")
    if dir and dir ~= "" then
        return dir
    end
    if src == "tests/mocks.lua" or src == "./tests/mocks.lua" then
        return "."
    end
    if src == "mocks.lua" or src == "./mocks.lua" then
        return ".."
    end
    return "."
end

M.REPO_ROOT = getRepoRoot()

local MOCKED_MODULES = {
    "device",
    "ffi/inkview",
    "ffi/inkview_h",
    "ffi/linux_input_h",
    "ffi/blitbuffer",
    "ffi/util",
    "ffi/archiver",
    "userpatch",
    "dispatcher",
    "ui/uimanager",
    "ui/time",
    "ui/event",
    "ui/geometry",
    "ui/font",
    "ui/bidi",
    "ui/network/manager",
    "ui/widget/textwidget",
    "ui/widget/progresswidget",
    "ui/widget/spinwidget",
    "ui/widget/inputdialog",
    "ui/widget/infomessage",
    "ui/widget/confirmbox",
    "ui/widget/sortwidget",
    "ui/elements/reader_menu_order",
    "ui/elements/filemanager_menu_order",
    "document/credocument",
    "apps/reader/readerui",
    "apps/reader/modules/readerview",
    "apps/reader/modules/readermenu",
    "apps/reader/modules/readerdogear",
    "apps/reader/modules/readerfont",
    "apps/reader/modules/readerhighlight",
    "apps/reader/modules/readeruserhyph",
    "apps/filemanager/filemanagermenu",
    "apps/filemanager/filemanager",
    "apps/filemanager/filemanagerutil",
    "datastorage",
    "libs/libkoreader-lfs",
    "logger",
    "gettext",
    "util",
    "datetime",
    "listmenu",
    "bookinfomanager",
    "socket.http",
    "socket",
    "socketutil",
    "json",
    "ffi/sha2",
}

local function utf8LenAndPrefix(s, max_chars)
    local len = #s
    local i = 1
    local count = 0
    local cut_byte = 0
    while i <= len do
        local b = s:byte(i)
        local char_len = 1
        if b >= 0xF0 then
            char_len = 4
        elseif b >= 0xE0 then
            char_len = 3
        elseif b >= 0xC0 then
            char_len = 2
        end
        count = count + 1
        if count <= max_chars then
            cut_byte = math.min(len, i + char_len - 1)
        end
        i = i + char_len
    end
    return count, s:sub(1, cut_byte)
end

function M.makeBB(w, h, bpp)
    bpp = bpp or 4
    local stride = w * bpp
    local size = stride * h
    local raw = size > 0 and C.malloc(size) or nil
    if raw ~= nil then
        ffi.fill(raw, size, 0xFF) -- pure white (0xFF == R=G=B=A)
        ffi.gc(raw, C.free)
    end
    local bb = {
        w = w,
        h = h,
        stride = stride,
        bpp = bpp,
        data = raw,
        _allocated = true,
    }
    function bb:getBytesPerPixel()
        return self.bpp
    end
    function bb:getBoundedRect(x, y, rw, rh)
        x = math.max(0, x or 0)
        y = math.max(0, y or 0)
        rw = math.min(rw or self.w, self.w - x)
        rh = math.min(rh or self.h, self.h - y)
        return x, y, math.max(0, rw), math.max(0, rh)
    end
    function bb:getPhysicalRect(x, y, rw, rh)
        return x, y, rw, rh
    end
    function bb:copy()
        local cp = M.makeBB(self.w, self.h, self.bpp)
        if self.data ~= nil and cp.data ~= nil then
            ffi.copy(cp.data, self.data, self.stride * self.h)
        end
        M.state.counts.bb_copy = M.state.counts.bb_copy + 1
        return cp
    end
    function bb:free()
        if self.data ~= nil then
            ffi.gc(self.data, nil)
            C.free(self.data)
            self.data = nil
            M.state.counts.bb_free = M.state.counts.bb_free + 1
        end
    end
    function bb:blitFullFrom(src)
        if self.data ~= nil and src.data ~= nil then
            ffi.copy(self.data, src.data, math.min(self.stride * self.h, src.stride * src.h))
        end
    end
    return bb
end

function M.setBBGray(bb)
    if bb.data ~= nil then
        ffi.fill(bb.data, bb.stride * bb.h, 0xCC)
    end
end

function M.setPixelRGB(bb, x, y, r, g, b, a)
    local p = ffi.cast("uint8_t*", bb.data)
    local idx = y * bb.stride + x * bb.bpp
    p[idx] = r
    p[idx + 1] = g
    p[idx + 2] = b
    if bb.bpp == 4 then
        p[idx + 3] = a or 0xFF
    end
end

function M.reset(opts)
    opts = opts or {}

    for _, name in ipairs(MOCKED_MODULES) do
        package.loaded[name] = nil
        package.preload[name] = nil
    end

    local bpp = opts.bpp or 4
    local full_w = opts.w or 1404
    local full_h = opts.h or 1872
    local full_bb = M.makeBB(full_w, full_h, bpp)
    local vp = opts.viewport
    if vp == nil and opts.use_viewport ~= false then
        vp = { x = 3, y = 2, w = 1398, h = 1864 }
    end

    local state = {
        now_us = 0,
        boot_offset_us = 0,
        os_time = opts.os_time or 1700000000,
        tasks = {},
        listeners = {},
        dirty_calls = {},
        logs = {},
        shown_widgets = {},
        closed_widgets = {},
        opened_links = {},
        saved_settings = {},
        painted_texts = {},
        painted_pbs = {},
        events_handled = {},
        margin_calls = {},
        inkview_calls = {},
        inkview_state = {
            task_active = 1,
            keylock = 0,
            fl_enabled = 1,
            fl_state = 50,
            fl_color = 30,
        },
        battery = {
            capacity = 88,
            charging = false,
            charged = false,
        },
        wifi_on = opts.wifi_on ~= false,
        wifi_connected = opts.wifi_connected == true,
        net_connect_ret = opts.net_connect_ret or 0,
        wifi_disable_calls = 0,
        standby_prevent_count = 0,
        last_wait_deadline = nil,
        wait_event_handler = nil,
        exec_calls = {},
        exec_handler = nil,
        data_dir = opts.data_dir or ".",
        patches_dir = opts.patches_dir or ((opts.data_dir or ".") .. "/patches"),
        real_fs_dir = opts.real_fs_dir,
        files = opts.files or {},
        archives = opts.archives or {},
        fm_open_calls = {},
        reader_show_calls = {},
        sleep_durations = {},
        dispatcher_actions = {},
        plugin_patch_funcs = {},
        bookinfo_settings = opts.bookinfo_settings or {},
        restart_prompts = {},
        http_requests = {},
        http_responses = opts.http_responses or {},
        route_ready_after = opts.route_ready_after,
        is_connected_calls = 0,
        resolv_conf = opts.resolv_conf == nil and "nameserver 192.168.1.1\n" or opts.resolv_conf,
        resolv_conf_reads = 0,
        counts = {
            text_new = 0,
            text_free = 0,
            text_paint = 0,
            pb_new = 0,
            pb_free = 0,
            pb_paint = 0,
            bb_copy = 0,
            bb_free = 0,
            force_repaint = 0,
            state_changed = 0,
            save_setting = 0,
            get_toc = 0,
            before_suspend = 0,
            after_resume = 0,
            screen_close = 0,
            uimanager_quit = 0,
            prevent_standby = 0,
            allow_standby = 0,
            archiver_open = 0,
            archiver_close = 0,
            archiver_write_open = 0,
            archiver_write_close = 0,
            fm_refresh = 0,
            fsync_file = 0,
            fsync_dir = 0,
        },
        scale_factor = opts.scale_factor or 2,
    }
    M.state = state

    local settings_store = {}
    _G.G_reader_settings = {
        readSetting = function(_, k)
            return settings_store[k]
        end,
        saveSetting = function(_, k, v)
            settings_store[k] = v
            state.counts.save_setting = state.counts.save_setting + 1
            table.insert(state.saved_settings, { key = k, value = v })
        end,
        isTrue = function(_, k)
            return settings_store[k] == true
        end,
    }
    if opts.initial_settings then
        for k, v in pairs(opts.initial_settings) do
            settings_store[k] = v
        end
    end

    local inkview_mock = {
        IsTaskActive = function() return state.inkview_state.task_active end,
        hw_get_keylock = function() return state.inkview_state.keylock end,
        GetFrontlightEnabled = function() return state.inkview_state.fl_enabled end,
        GetFrontlightState = function() return state.inkview_state.fl_state end,
        SetFrontlightEnabled = function(v) state.inkview_state.fl_enabled = v end,
        SetFrontlightState = function(v) state.inkview_state.fl_state = v end,
        GetFrontlightColor = function() return state.inkview_state.fl_color end,
        SetFrontlightColor = function(v) state.inkview_state.fl_color = v end,
        WiFiPower = function(v)
            state.wifi_on = (v ~= 0)
            if v == 0 then
                state.wifi_connected = false
            end
            table.insert(state.inkview_calls, { fn = "WiFiPower", v = v })
        end,
        NetConnect = function(name)
            local ret = state.net_connect_ret or 0
            state.wifi_connected = (ret == 0)
            table.insert(state.inkview_calls, { fn = "NetConnect", name = name, ret = ret })
            return ret
        end,
        NetDisconnect = function()
            state.wifi_connected = false
            table.insert(state.inkview_calls, { fn = "NetDisconnect" })
        end,
        PartialUpdate = function(x, y, w, h)
            table.insert(state.inkview_calls, { fn = "PartialUpdate", x = x, y = y, w = w, h = h })
        end,
        PartialUpdateHQ = function(x, y, w, h)
            table.insert(state.inkview_calls, { fn = "PartialUpdateHQ", x = x, y = y, w = w, h = h })
        end,
        FullUpdate = function()
            table.insert(state.inkview_calls, { fn = "FullUpdate" })
        end,
        FullUpdateHQ = function()
            table.insert(state.inkview_calls, { fn = "FullUpdateHQ" })
        end,
        adjustAreaDefault = function(data, line_len, vw, vh)
            table.insert(state.inkview_calls, { fn = "adjustAreaDefault", data = data, line_len = line_len, vw = vw, vh = vh })
            -- Simulate in-place saturation adjustment mutating the first byte so restore can be verified
            if data ~= nil then
                local p = ffi.cast("uint8_t*", data)
                p[0] = (p[0] + 17) % 256
            end
        end,
        OpenBook = function(path, params, flags)
            table.insert(state.inkview_calls, {
                fn = "OpenBook",
                path = path,
                params = params,
                flags = flags,
            })
            return 1
        end,
    }
    package.preload["ffi/inkview"] = function() return inkview_mock end
    package.preload["ffi/inkview_h"] = function() return true end
    package.preload["ffi/linux_input_h"] = function() return true end

    package.preload["ffi/archiver"] = function()
        local Reader = {}
        function Reader:new()
            local o = { _opened = false }
            setmetatable(o, { __index = self })
            return o
        end
        function Reader:open(path)
            local arc_entries = state.archives[path]
            if not arc_entries then
                return nil
            end
            self._entries = arc_entries
            self._opened = true
            state.counts.archiver_open = state.counts.archiver_open + 1
            return true
        end
        function Reader:iterate()
            local idx = 0
            local entries = self._entries or {}
            return function()
                idx = idx + 1
                local e = entries[idx]
                if not e then
                    return nil
                end
                return { index = idx, path = e.path, mode = e.mode or "file", size = #(e.data or "") }
            end
        end
        function Reader:extractToMemory(key)
            local entries = self._entries or {}
            if type(key) == "number" then
                local e = entries[key]
                return e and (e.mode or "file") == "file" and e.data or nil
            end
            for _, e in ipairs(entries) do
                if e.path == key and (e.mode or "file") == "file" then
                    return e.data
                end
            end
            return nil
        end
        function Reader:close()
            if self._opened then
                self._opened = false
                self._entries = nil
                state.counts.archiver_close = state.counts.archiver_close + 1
            end
        end

        local Writer = {}
        function Writer:new()
            local o = { _opened = false, _entries = {} }
            setmetatable(o, { __index = self })
            return o
        end
        function Writer:open(path, format)
            if state.archiver_write_fail == "open" then
                self.err = "mock open failed"
                return nil
            end
            self._path = path
            self._format = format
            self._entries = {}
            self._opened = true
            state.counts.archiver_write_open = state.counts.archiver_write_open + 1
            return true
        end
        function Writer:setZipCompression(method)
            self._compression = method
            return true
        end
        function Writer:addFileFromMemory(entry_path, content)
            if state.archiver_write_fail == "add" then
                self.err = "mock write failed"
                return nil
            end
            table.insert(self._entries, { path = entry_path, mode = "file", data = content })
            return true
        end
        function Writer:close()
            if not self._opened then
                return true
            end
            self._opened = false
            state.counts.archiver_write_close = state.counts.archiver_write_close + 1
            if state.archiver_write_fail == "close" then
                self.err = "mock close failed"
                return false
            end
            state.archives[self._path] = self._entries
            local f = io.open(self._path, "wb")
            if f then
                f:write("MOCKZIP")
                f:close()
            end
            return true
        end
        return { Reader = Reader, Writer = Writer }
    end

    local Blitbuffer = {
        COLOR_BLACK = { r = 0, g = 0, b = 0, a = 255 },
        COLOR_WHITE = { r = 255, g = 255, b = 255, a = 255 },
        COLOR_GRAY = { r = 170, g = 170, b = 170, a = 255 },
        COLOR_GRAY_5 = { r = 85, g = 85, b = 85, a = 255 },
        COLOR_DARK_GRAY = { r = 136, g = 136, b = 136, a = 255 },
    }
    function Blitbuffer.colorFromString(value)
        if type(value) ~= "string" then
            return nil
        end
        value = value:gsub("#", "")
        if #value == 8 then
            return {
                r = tonumber(value:sub(1, 2), 16),
                g = tonumber(value:sub(3, 4), 16),
                b = tonumber(value:sub(5, 6), 16),
                a = tonumber(value:sub(7, 8), 16),
            }
        elseif #value == 6 then
            return {
                r = tonumber(value:sub(1, 2), 16),
                g = tonumber(value:sub(3, 4), 16),
                b = tonumber(value:sub(5, 6), 16),
                a = 0xFF,
            }
        elseif #value == 2 then
            local v = tonumber(value:sub(1, 2), 16)
            return { r = v, g = v, b = v, a = 0xFF }
        end
        return nil
    end
    package.preload["ffi/blitbuffer"] = function() return Blitbuffer end

    package.preload["ffi/util"] = function()
        return {
            sleep = function(sec)
                table.insert(state.sleep_durations, sec)
            end,
            fsyncOpenedFile = function()
                state.counts.fsync_file = state.counts.fsync_file + 1
                return 0
            end,
            fsyncDirectory = function()
                state.counts.fsync_dir = state.counts.fsync_dir + 1
                return 0
            end,
            template = function(fmt, ...)
                local args = { ... }
                return (tostring(fmt):gsub("%%(%d+)", function(idx)
                    local v = args[tonumber(idx)]
                    return v ~= nil and tostring(v) or ""
                end))
            end,
        }
    end

    package.preload["userpatch"] = function()
        return {
            getUpValue = function(func_obj, up_value_name)
                if type(func_obj) ~= "function" then
                    return nil
                end
                local idx = 1
                while true do
                    local name, val = debug.getupvalue(func_obj, idx)
                    if not name then break end
                    if name == up_value_name then
                        return val, idx
                    end
                    idx = idx + 1
                end
            end,
            replaceUpValue = function(func_obj, up_value_idx, replacement_obj)
                debug.setupvalue(func_obj, up_value_idx, replacement_obj)
            end,
            registerPatchPluginFunc = function(plugin_name, patch_func)
                if not state.plugin_patch_funcs[plugin_name] then
                    state.plugin_patch_funcs[plugin_name] = {}
                end
                table.insert(state.plugin_patch_funcs[plugin_name], patch_func)
            end,
        }
    end

    package.preload["dispatcher"] = function()
        return {
            registerAction = function(_, name, val)
                state.dispatcher_actions[name] = val
                return true
            end,
        }
    end

    package.preload["logger"] = function()
        local function log(lvl)
            return function(...)
                local parts = {}
                for i = 1, select("#", ...) do
                    parts[i] = tostring(select(i, ...))
                end
                table.insert(state.logs, { level = lvl, msg = table.concat(parts, " ") })
            end
        end
        return {
            dbg = log("dbg"),
            info = log("info"),
            warn = log("warn"),
            err = log("err"),
        }
    end

    package.preload["gettext"] = function()
        return function(s) return s end
    end

    package.preload["util"] = function()
        local bit = require("bit")
        local function unicodeCodepointToUtf8(c)
            if not c or c < 0 then
                return "\239\191\189"
            elseif c < 0x80 then
                return string.char(c)
            elseif c < 0x800 then
                return string.char(bit.bor(0xC0, bit.rshift(c, 6)), bit.bor(0x80, bit.band(c, 0x3F)))
            elseif c < 0x10000 then
                if c >= 0xD800 and c <= 0xDFFF then
                    return "\239\191\189"
                end
                return string.char(
                    bit.bor(0xE0, bit.rshift(c, 12)),
                    bit.bor(0x80, bit.band(bit.rshift(c, 6), 0x3F)),
                    bit.bor(0x80, bit.band(c, 0x3F))
                )
            elseif c < 0x110000 then
                return string.char(
                    bit.bor(0xF0, bit.rshift(c, 18)),
                    bit.bor(0x80, bit.band(bit.rshift(c, 12), 0x3F)),
                    bit.bor(0x80, bit.band(bit.rshift(c, 6), 0x3F)),
                    bit.bor(0x80, bit.band(c, 0x3F))
                )
            end
            return "\239\191\189"
        end
        local html_entities = {
            { "&lt;", "<" },
            { "&gt;", ">" },
            { "&quot;", '"' },
            { "&apos;", "'" },
            { "&nbsp;", "\194\160" },
            { "&#(%d+);", function(x) return unicodeCodepointToUtf8(tonumber(x)) end },
            { "&#x(%x+);", function(x) return unicodeCodepointToUtf8(tonumber(x, 16)) end },
            { "&amp;", "&" },
        }
        return {
            cleanupSelectedText = function(s)
                if type(s) ~= "string" then return "" end
                return (s:gsub("^%s+", ""):gsub("%s+$", ""))
            end,
            htmlEntitiesToUtf8 = function(text)
                for _, t in ipairs(html_entities) do
                    text = text:gsub(t[1], t[2])
                end
                return text
            end,
            getFriendlySize = function(size, right_align)
                local frac_format = right_align and "%6.1f" or "%.1f"
                local deci_format = right_align and "%6d" or "%d"
                size = tonumber(size)
                if not size or type(size) ~= "number" then return end
                if size > 1000 * 1000 * 1000 then
                    return string.format(frac_format .. " GB", size / 1000 / 1000 / 1000)
                end
                if size > 1000 * 1000 then
                    return string.format(frac_format .. " MB", size / 1000 / 1000)
                end
                if size > 1000 then
                    return string.format(frac_format .. " kB", size / 1000)
                end
                return string.format(deci_format .. " B", size)
            end,
            splitToArray = function(str, sep)
                local res = {}
                local start = 1
                while true do
                    local pos = str:find(sep, start, true)
                    if not pos then
                        res[#res + 1] = str:sub(start)
                        break
                    end
                    res[#res + 1] = str:sub(start, pos - 1)
                    start = pos + #sep
                end
                return res
            end,
            shell_escape = function(args)
                local res = {}
                for _, arg in ipairs(args) do
                    res[#res + 1] = "'" .. tostring(arg):gsub("'", "'\\''") .. "'"
                end
                return table.concat(res, " ")
            end,
        }
    end

    package.preload["datetime"] = function()
        return {
            secondsToHour = function(sec, twelve)
                return twelve and "1:05 PM" or "13:05"
            end,
        }
    end

    package.preload["ui/time"] = function()
        local SCALE = 1000000
        return {
            now = function() return state.now_us end,
            boottime_or_realtime = function() return state.now_us + state.boot_offset_us end,
            s = function(v) return math.floor(v * SCALE + 0.5) end,
            ms = function(v) return math.floor(v * 1000 + 0.5) end,
            us = function(v) return math.floor(v + 0.5) end,
            to_ms = function(t) return t / 1000 end,
            to_s = function(t) return t / SCALE end,
        }
    end

    package.preload["ui/event"] = function()
        local Event = {}
        function Event:new(name, ...)
            return { name = name, args = { ... } }
        end
        return Event
    end

    package.preload["ui/geometry"] = function()
        local Geom = {}
        function Geom:new(o)
            o = o or {}
            setmetatable(o, { __index = self })
            return o
        end
        return Geom
    end

    package.preload["ui/bidi"] = function()
        return {
            auto = function(s) return s end,
        }
    end

    package.preload["ui/font"] = function()
        return {
            getFace = function(_, name, size)
                return { name = name, size = size }
            end,
        }
    end

    local UIManager = {}
    function UIManager:scheduleIn(sec, fn, ...)
        table.insert(state.tasks, {
            when_us = state.now_us + math.floor(sec * 1000000 + 0.5),
            sec = sec,
            fn = fn,
            args = { ... },
        })
        table.sort(state.tasks, function(a, b) return a.when_us < b.when_us end)
    end
    function UIManager:unschedule(fn)
        for i = #state.tasks, 1, -1 do
            if state.tasks[i].fn == fn then
                table.remove(state.tasks, i)
            end
        end
    end
    function UIManager:nextTick(fn, ...)
        return self:scheduleIn(0, fn, ...)
    end
    function UIManager:tickAfterNext(fn, ...)
        local wrapper = function(...)
            self:nextTick(fn, ...)
        end
        self:nextTick(wrapper, ...)
        return wrapper
    end
    function UIManager:broadcastEvent(ev)
        local method = "on" .. tostring(ev.name)
        for _, listener in ipairs(state.listeners) do
            if type(listener[method]) == "function" then
                listener[method](listener, unpack(ev.args or {}))
            end
        end
    end
    function UIManager:setDirty(widget, refreshtype, region)
        table.insert(state.dirty_calls, {
            widget = widget,
            refreshtype = refreshtype,
            region = region,
        })
    end
    function UIManager:show(widget)
        table.insert(state.shown_widgets, widget)
        if widget and type(widget.onShow) == "function" then
            widget:onShow()
        elseif widget and widget.timeout then
            widget._timeout_func = function()
                widget._timeout_func = nil
                UIManager:close(widget)
            end
            UIManager:scheduleIn(widget.timeout, widget._timeout_func)
        end
    end
    function UIManager:close(widget)
        table.insert(state.closed_widgets, widget)
        if widget and type(widget.onCloseWidget) == "function" then
            widget:onCloseWidget()
        else
            if widget and widget._timeout_func then
                UIManager:unschedule(widget._timeout_func)
                widget._timeout_func = nil
            end
            if widget and widget.dismiss_callback then
                local cb = widget.dismiss_callback
                widget.dismiss_callback = nil
                cb()
            end
        end
    end
    function UIManager:forceRePaint(...)
        state.counts.force_repaint = state.counts.force_repaint + 1
        return "repainted"
    end
    function UIManager:quit(...)
        state.counts.uimanager_quit = state.counts.uimanager_quit + 1
    end
    function UIManager:preventStandby()
        state.standby_prevent_count = state.standby_prevent_count + 1
        state.counts.prevent_standby = state.counts.prevent_standby + 1
    end
    function UIManager:allowStandby()
        assert(state.standby_prevent_count > 0, "allowStandby called with standby_prevent_count == 0")
        state.standby_prevent_count = state.standby_prevent_count - 1
        state.counts.allow_standby = state.counts.allow_standby + 1
    end
    function UIManager:getTopmostVisibleWidget()
        return state.topmost_widget
    end
    function UIManager:askForRestart(text)
        table.insert(state.restart_prompts, { text = text })
    end
    package.preload["ui/uimanager"] = function() return UIManager end

    package.preload["ui/network/manager"] = function()
        local NetworkMgr
        local function keepWifiAlive()
            UIManager:unschedule(keepWifiAlive)
            if state.wifi_on then
                UIManager:scheduleIn(30, keepWifiAlive)
            end
        end
        NetworkMgr = {
            turnOnWifi = function(_, complete_callback)
                inkview_mock.WiFiPower(1)
                inkview_mock.NetConnect(nil)
                keepWifiAlive()
                if complete_callback then
                    complete_callback()
                end
            end,
            isWifiOn = function()
                return state.wifi_on
            end,
            isConnected = function()
                state.is_connected_calls = state.is_connected_calls + 1
                if state.route_ready_after and state.wifi_connected then
                    return state.is_connected_calls >= state.route_ready_after
                end
                return state.wifi_connected
            end,
            turnOffWifi = function(_, complete_callback)
                inkview_mock.NetDisconnect()
                if complete_callback then
                    complete_callback()
                end
            end,
            disableWifi = function(self, cb)
                state.wifi_disable_calls = state.wifi_disable_calls + 1
                state.wifi_connected = false
                state.wifi_on = false
                self:turnOffWifi(cb)
            end,
        }
        return NetworkMgr
    end

    local Screen = {
        full_bb = full_bb,
        bb = vp and M.makeBB(vp.w, vp.h, bpp) or full_bb,
        data = full_bb.data,
        _finfo = { line_length = full_bb.stride },
        _vinfo = { width = full_bb.w, height = full_bb.h },
        panel_has_color = true,
        debug = function(...) end,
    }
    function Screen:getWidth()
        return self.bb.w
    end
    function Screen:getHeight()
        return self.bb.h
    end
    function Screen:scaleBySize(v)
        return v * state.scale_factor
    end
    function Screen:close(...)
        state.counts.screen_close = state.counts.screen_close + 1
    end

    local Device
    local powerd = {
        is_fl_on = false,
        fl_intensity = state.inkview_state.fl_state,
        fl_warmth = state.inkview_state.fl_color,
    }
    function powerd:isFrontlightOn()
        return state.inkview_state.fl_enabled > 0
    end
    function powerd:frontlightIntensityHW()
        self.fl_intensity = math.max(0, state.inkview_state.fl_state)
        if Device:hasNaturalLight() then
            self.fl_warmth = math.max(0, state.inkview_state.fl_color)
        end
        return self.fl_intensity
    end
    function powerd:frontlightIntensity()
        if not self:isFrontlightOn() then return 0 end
        return self:frontlightIntensityHW()
    end
    function powerd:frontlightWarmth()
        return self:frontlightIntensityHW() and self.fl_warmth
    end
    function powerd:getCapacity()
        return state.battery.capacity
    end
    function powerd:isCharging()
        return state.battery.charging
    end
    function powerd:isCharged()
        return state.battery.charged
    end
    function powerd:getBatterySymbol(is_charged, is_charging, cap)
        if is_charged then return "" end
        if is_charging then return "" end
        return ""
    end
    function powerd:stateChanged()
        state.counts.state_changed = state.counts.state_changed + 1
        UIManager:broadcastEvent({ name = "FrontlightStateChanged", args = {} })
    end
    function powerd:beforeSuspend()
        state.counts.before_suspend = state.counts.before_suspend + 1
        UIManager:broadcastEvent({ name = "Suspend", args = {} })
    end
    function powerd:afterResume()
        state.counts.after_resume = state.counts.after_resume + 1
        UIManager:broadcastEvent({ name = "Resume", args = {} })
    end

    local input_obj = {
        adjust_hooks = {},
        event_map = {
            [-25] = "RPgFwd",
            [-24] = "RPgBack",
            [104] = "LPgFwd",
            [35] = "SleepCover",
            [116] = "Power",
        },
        event_map_adapter = {
            SleepCover = function() end,
        },
        fake_event_set = {},
    }
    function input_obj:registerEventAdjustHook(fn, params)
        table.insert(self.adjust_hooks, { fn = fn, params = params })
    end
    function input_obj:runAdjustHooks(ev)
        for _, h in ipairs(self.adjust_hooks) do
            h.fn(self, ev, h.params)
        end
    end
    function input_obj:waitEvent(now, deadline)
        state.last_wait_deadline = deadline
        if state.wait_event_handler then
            return state.wait_event_handler(self, now, deadline)
        end
        return nil
    end

    Device = {
        screen = Screen,
        input = input_obj,
        isPocketBook = function() return opts.is_pocketbook ~= false end,
        hasColorScreen = function() return opts.has_color ~= false end,
        hasFrontlight = function() return opts.has_frontlight ~= false end,
        hasNaturalLight = function() return opts.has_natural_light ~= false end,
        hasBattery = function() return opts.has_battery ~= false end,
        isCervantes = function() return false end,
        isKobo = function() return false end,
        canOpenLink = function() return opts.can_open_link ~= false end,
        openLink = function(_, url) table.insert(state.opened_links, url) end,
        getPowerDevice = function() return powerd end,
    }
    package.preload["device"] = function() return Device end

    package.preload["ui/widget/textwidget"] = function()
        local TextWidget = {}
        function TextWidget:new(o)
            o = o or {}
            state.counts.text_new = state.counts.text_new + 1
            local char_w = (o.face and o.face.size or 14) * 0.6
            local count = utf8LenAndPrefix(o.text or "", math.huge)
            o._full_w = math.floor(count * char_w)
            o._char_w = char_w
            o._line_h = math.floor((o.face and o.face.size or 14) * 1.4)
            setmetatable(o, { __index = self })
            return o
        end
        function TextWidget:getFittedText()
            local text = self.text or ""
            if not self.max_width or self._full_w <= self.max_width then
                return text, nil
            end
            local max_chars = math.max(0, math.floor(self.max_width / self._char_w))
            local _, prefix = utf8LenAndPrefix(text, max_chars)
            return prefix, true
        end
        function TextWidget:getSize()
            local count = utf8LenAndPrefix(self.text or "", math.huge)
            return { w = math.floor(count * self._char_w), h = self._line_h }
        end
        function TextWidget:paintTo(bb, x, y)
            state.counts.text_paint = state.counts.text_paint + 1
            local sz = self:getSize()
            table.insert(state.painted_texts, {
                text = self.text,
                x = x,
                y = y,
                w = sz.w,
                h = sz.h,
            })
        end
        function TextWidget:free()
            state.counts.text_free = state.counts.text_free + 1
        end
        return TextWidget
    end

    package.preload["ui/widget/progresswidget"] = function()
        local ProgressWidget = {}
        function ProgressWidget:new(o)
            o = o or {}
            state.counts.pb_new = state.counts.pb_new + 1
            setmetatable(o, { __index = self })
            return o
        end
        function ProgressWidget:updateStyle(thick, height)
            if height then
                self.height = Screen:scaleBySize(height)
            end
        end
        function ProgressWidget:getSize()
            return { w = self.width, h = self.height }
        end
        function ProgressWidget:setPercentage(pct)
            self.percentage = pct
        end
        function ProgressWidget:paintTo(bb, x, y)
            assert(self.fillcolor ~= nil, "ProgressWidget fillcolor is nil")
            assert(self.bgcolor ~= nil, "ProgressWidget bgcolor is nil")
            assert(self.bordercolor ~= nil, "ProgressWidget bordercolor is nil")
            state.counts.pb_paint = state.counts.pb_paint + 1
            table.insert(state.painted_pbs, {
                x = x,
                y = y,
                w = self.width,
                h = self.height,
                pct = self.percentage,
                ticks = self.ticks,
                last = self.last,
                fillcolor = self.fillcolor,
                bgcolor = self.bgcolor,
                bordercolor = self.bordercolor,
            })
        end
        function ProgressWidget:free()
            state.counts.pb_free = state.counts.pb_free + 1
        end
        return ProgressWidget
    end

    package.preload["ui/widget/spinwidget"] = function()
        return {
            new = function(_, o) return o end,
        }
    end
    package.preload["ui/widget/inputdialog"] = function()
        return {
            new = function(_, o)
                o._text = o.input or ""
                function o:getInputText() return self._text end
                function o:onShowKeyboard() end
                return o
            end,
        }
    end
    package.preload["ui/widget/infomessage"] = function()
        local InfoMessage = {}
        function InfoMessage:new(o)
            o = o or {}
            if o.show_delay then
                o.invisible = true
            end
            setmetatable(o, { __index = self })
            return o
        end
        function InfoMessage:onShow()
            if self.show_delay and self.invisible then
                self._delayed_show_action = function()
                    self._delayed_show_action = nil
                    self.invisible = false
                    self:onShow()
                end
                UIManager:scheduleIn(self.show_delay, self._delayed_show_action)
                return true
            end
            if self.timeout then
                self._timeout_func = function()
                    self._timeout_func = nil
                    UIManager:close(self)
                end
                UIManager:scheduleIn(self.timeout, self._timeout_func)
            end
            return true
        end
        function InfoMessage:onCloseWidget()
            if self._timeout_func then
                UIManager:unschedule(self._timeout_func)
                self._timeout_func = nil
            end
            if self._delayed_show_action then
                UIManager:unschedule(self._delayed_show_action)
                self._delayed_show_action = nil
            end
            if self.dismiss_callback then
                self.dismiss_callback()
                if not self.is_infomessage then
                    self.dismiss_callback = nil
                end
            end
        end
        return InfoMessage
    end
    package.preload["ui/widget/confirmbox"] = function()
        return {
            new = function(_, o)
                o = o or {}
                o._is_confirmbox = true
                return o
            end,
        }
    end
    package.preload["ui/widget/sortwidget"] = function()
        return {
            new = function(_, o) return o end,
        }
    end
    package.preload["ui/elements/reader_menu_order"] = function()
        return { setting = {}, tools = { "----------------------------", "more_tools" } }
    end
    package.preload["ui/elements/filemanager_menu_order"] = function()
        return { tools = { "----------------------------", "more_tools" } }
    end

    local ReaderView = {
        paint_calls = 0,
        recurse_once = false,
    }
    function ReaderView:new(o)
        o = o or {}
        setmetatable(o, { __index = self })
        return o
    end
    function ReaderView:paintTo(bb, x, y)
        ReaderView.paint_calls = ReaderView.paint_calls + 1
        if ReaderView.recurse_once then
            ReaderView.recurse_once = false
            self:paintTo(bb, x, y)
        end
    end
    function ReaderView:onCloseDocument() end
    function ReaderView:onCloseWidget() end
    package.preload["apps/reader/modules/readerview"] = function() return ReaderView end

    local ReaderMenu = {}
    function ReaderMenu:new(o)
        o = o or { menu_items = {} }
        setmetatable(o, { __index = self })
        if o.init then
            o:init()
        end
        return o
    end
    function ReaderMenu:init()
        self.menu_items = self.menu_items or {}
    end
    function ReaderMenu:setUpdateItemTable() end
    package.preload["apps/reader/modules/readermenu"] = function() return ReaderMenu end

    local FileManagerMenu = {}
    function FileManagerMenu:new(o)
        o = o or { menu_items = {} }
        setmetatable(o, { __index = self })
        if o.init then
            o:init()
        end
        return o
    end
    function FileManagerMenu:init()
        self.menu_items = self.menu_items or {}
    end
    function FileManagerMenu:setUpdateItemTable() end
    package.preload["apps/filemanager/filemanagermenu"] = function() return FileManagerMenu end

    local FileManager = { instance = nil }
    function FileManager:addFileDialogButtons(row_id, row_func)
        self.file_dialog_added_buttons = self.file_dialog_added_buttons or { index = {} }
        if self.file_dialog_added_buttons.index[row_id] == nil then
            table.insert(self.file_dialog_added_buttons, row_func)
            self.file_dialog_added_buttons.index[row_id] = #self.file_dialog_added_buttons
        end
    end
    function FileManager:removeFileDialogButtons(row_id)
        local index = self.file_dialog_added_buttons and self.file_dialog_added_buttons.index[row_id]
        if index ~= nil then
            table.remove(self.file_dialog_added_buttons, index)
            if #self.file_dialog_added_buttons == 0 then
                self.file_dialog_added_buttons = nil
            else
                self.file_dialog_added_buttons.index[row_id] = nil
                for id, idx in pairs(self.file_dialog_added_buttons.index) do
                    if idx > index then
                        self.file_dialog_added_buttons.index[id] = idx - 1
                    end
                end
            end
        end
    end
    function FileManager.getMenuInstance()
        return FileManager.instance.file_chooser
    end
    function FileManager:onRefresh()
        state.counts.fm_refresh = state.counts.fm_refresh + 1
        return true
    end
    package.preload["apps/filemanager/filemanager"] = function() return FileManager end

    local ReaderUI = { instance = nil }
    function ReaderUI:showReader(file, provider, seamless, is_provider_forced, after_open_callback)
        table.insert(state.reader_show_calls, {
            file = file,
            provider = provider,
            seamless = seamless,
            is_provider_forced = is_provider_forced,
        })
    end
    package.preload["apps/reader/readerui"] = function() return ReaderUI end

    package.preload["apps/filemanager/filemanagerutil"] = function()
        return {
            openFile = function(ui, file, caller_pre_callback, no_dialog, after_open_callback)
                table.insert(state.fm_open_calls, {
                    ui = ui,
                    file = file,
                    no_dialog = no_dialog,
                })
                if not ui or not ui.document then
                    ReaderUI:showReader(file, nil, nil, nil, after_open_callback)
                end
            end,
        }
    end

    package.preload["datastorage"] = function()
        return {
            getDataDir = function()
                return state.data_dir
            end,
            getPatchesDir = function()
                return state.patches_dir
            end,
        }
    end

    package.preload["libs/libkoreader-lfs"] = function()
        return {
            attributes = function(path, attr)
                local mode = state.files[path]
                local size
                if not mode and state.real_fs_dir and path:sub(1, #state.real_fs_dir) == state.real_fs_dir then
                    local f = io.open(path, "rb")
                    if f then
                        local ok_read = f:read(0)
                        if ok_read ~= nil then
                            mode = "file"
                            size = f:seek("end") or 0
                        else
                            mode = "directory"
                        end
                        f:close()
                    end
                end
                if not mode then
                    return nil
                end
                if attr == "mode" then
                    return mode
                elseif attr == "size" then
                    return size
                end
                return { mode = mode, size = size }
            end,
            mkdir = function(path)
                return C.mkdir(path, 493) == 0
            end,
            dir = function(path)
                local entries = {}
                local p = io.popen("ls -a -- " .. shellQuote(path) .. " 2>/dev/null")
                if p then
                    for name in p:lines() do
                        table.insert(entries, name)
                    end
                    p:close()
                end
                local i = 0
                return function()
                    i = i + 1
                    return entries[i]
                end
            end,
        }
    end

    local bit = require("bit")
    local band, bor, bxor, bnot, lshift, rshift, rol = bit.band, bit.bor, bit.bxor, bit.bnot, bit.lshift, bit.rshift, bit.rol
    local function sha1Hex(msg)
        local len = #msg
        local bit_len = len * 8
        local pad_len = (55 - len) % 64
        local padded = msg .. "\128" .. string.rep("\0", pad_len)
            .. string.char(
                0, 0, 0, 0,
                band(rshift(bit_len, 24), 0xFF),
                band(rshift(bit_len, 16), 0xFF),
                band(rshift(bit_len, 8), 0xFF),
                band(bit_len, 0xFF)
            )
        local h0, h1, h2, h3, h4 = 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0
        local w = {}
        for chunk = 1, #padded, 64 do
            for j = 0, 15 do
                local b1, b2, b3, b4 = padded:byte(chunk + j * 4, chunk + j * 4 + 3)
                w[j] = bor(lshift(b1, 24), lshift(b2, 16), lshift(b3, 8), b4)
            end
            for j = 16, 79 do
                w[j] = rol(bxor(w[j - 3], w[j - 8], w[j - 14], w[j - 16]), 1)
            end
            local a, b, c, d, e = h0, h1, h2, h3, h4
            for j = 0, 79 do
                local f, k
                if j < 20 then
                    f, k = bor(band(b, c), band(bnot(b), d)), 0x5A827999
                elseif j < 40 then
                    f, k = bxor(b, c, d), 0x6ED9EBA1
                elseif j < 60 then
                    f, k = bor(band(b, c), band(b, d), band(c, d)), 0x8F1BBCDC
                else
                    f, k = bxor(b, c, d), 0xCA62C1D6
                end
                local tmp = (rol(a, 5) + f + e + k + w[j]) % 4294967296
                e, d, c, b, a = d, c, rol(b, 30), a, tmp
            end
            h0 = (h0 + a) % 4294967296
            h1 = (h1 + b) % 4294967296
            h2 = (h2 + c) % 4294967296
            h3 = (h3 + d) % 4294967296
            h4 = (h4 + e) % 4294967296
        end
        return string.format("%08x%08x%08x%08x%08x", h0, h1, h2, h3, h4)
    end
    M.sha1 = sha1Hex
    package.preload["ffi/sha2"] = function()
        return { sha1 = sha1Hex }
    end

    package.preload["socket"] = function()
        return {
            skip = function(n, ...)
                return select(n + 1, ...)
            end,
        }
    end

    package.preload["socketutil"] = function()
        return {
            LARGE_BLOCK_TIMEOUT = 10,
            LARGE_TOTAL_TIMEOUT = 30,
            set_timeout = function() end,
            reset_timeout = function() end,
            table_sink = function(t)
                return function(chunk)
                    if chunk then
                        t[#t + 1] = chunk
                    end
                    return 1
                end
            end,
        }
    end

    package.preload["socket.http"] = function()
        return {
            request = function(req)
                table.insert(state.http_requests, {
                    url = req.url,
                    method = req.method,
                    headers = req.headers,
                })
                local resp = state.http_responses[req.url]
                if type(resp) == "function" then
                    resp = resp(req)
                end
                if not resp then
                    return nil, 404, {}, "HTTP/1.1 404 Not Found"
                end
                local code = resp.code or 200
                if resp.body and req.sink then
                    req.sink(resp.body)
                    req.sink(nil)
                end
                return 1, code, resp.headers or {}, resp.status or ("HTTP/1.1 " .. tostring(code))
            end,
        }
    end

    package.preload["json"] = function()
        local function skipWs(s, i)
            return s:match("^%s*()", i)
        end
        local parseValue
        local function parseString(s, i)
            i = i + 1
            local out = {}
            while i <= #s do
                local c = s:sub(i, i)
                if c == '"' then
                    return table.concat(out), i + 1
                elseif c == "\\" then
                    local esc = s:sub(i + 1, i + 1)
                    local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", n = "\n", r = "\r", t = "\t" }
                    out[#out + 1] = map[esc] or esc
                    i = i + 2
                else
                    out[#out + 1] = c
                    i = i + 1
                end
            end
            error("unterminated JSON string")
        end
        local function parseArray(s, i)
            local arr = {}
            i = skipWs(s, i + 1)
            if s:sub(i, i) == "]" then
                return arr, i + 1
            end
            while true do
                local val
                val, i = parseValue(s, i)
                arr[#arr + 1] = val
                i = skipWs(s, i)
                local sep = s:sub(i, i)
                if sep == "]" then
                    return arr, i + 1
                elseif sep == "," then
                    i = skipWs(s, i + 1)
                else
                    error("invalid JSON array")
                end
            end
        end
        local function parseObject(s, i)
            local obj = {}
            i = skipWs(s, i + 1)
            if s:sub(i, i) == "}" then
                return obj, i + 1
            end
            while true do
                if s:sub(i, i) ~= '"' then
                    error("invalid JSON object key")
                end
                local key, val
                key, i = parseString(s, i)
                i = skipWs(s, i)
                if s:sub(i, i) ~= ":" then
                    error("expected ':' in JSON object")
                end
                val, i = parseValue(s, skipWs(s, i + 1))
                obj[key] = val
                i = skipWs(s, i)
                local sep = s:sub(i, i)
                if sep == "}" then
                    return obj, i + 1
                elseif sep == "," then
                    i = skipWs(s, i + 1)
                else
                    error("invalid JSON object")
                end
            end
        end
        parseValue = function(s, i)
            i = skipWs(s, i)
            local c = s:sub(i, i)
            if c == '"' then
                return parseString(s, i)
            elseif c == "[" then
                return parseArray(s, i)
            elseif c == "{" then
                return parseObject(s, i)
            elseif s:sub(i, i + 3) == "true" then
                return true, i + 4
            elseif s:sub(i, i + 4) == "false" then
                return false, i + 5
            elseif s:sub(i, i + 3) == "null" then
                return nil, i + 4
            else
                local num_str, next_i = s:match("^(%-?%d+%.?%d*[eE]?[%+%-]?%d*)()", i)
                local num = tonumber(num_str)
                if num then
                    return num, next_i
                end
                error("invalid JSON value at " .. tostring(i))
            end
        end
        return {
            decode = function(s)
                if type(s) ~= "string" then
                    error("expected string")
                end
                local val = parseValue(s, 1)
                return val
            end,
        }
    end

    local ReaderFont = {}
    function ReaderFont:onReadSettings()
        self._applied_font_size = self.configurable and self.configurable.font_size
    end
    function ReaderFont:onSetFontSize(size)
        if self.configurable then
            self.configurable.font_size = size
        end
        return true
    end
    package.preload["apps/reader/modules/readerfont"] = function() return ReaderFont end

    local ReaderHighlight = {
        _highlight_buttons = {},
    }
    function ReaderHighlight:init()
        self._highlight_buttons = {}
    end
    function ReaderHighlight:addToHighlightDialog(idx, fn_button)
        self._highlight_buttons[idx] = fn_button
    end
    package.preload["apps/reader/modules/readerhighlight"] = function() return ReaderHighlight end

    local ReaderUserHyph = {}
    function ReaderUserHyph:isAvailable() return true end
    function ReaderUserHyph:getDictionaryPath() return "/tmp/user.hyph" end
    function ReaderUserHyph:loadDictionary(path, force)
        self._last_load = { path = path, force = force }
    end
    function ReaderUserHyph:loadUserDictionary(reload)
        self:loadDictionary(self:isAvailable() and self:getDictionaryPath() or "", reload and true or false)
    end
    package.preload["apps/reader/modules/readeruserhyph"] = function() return ReaderUserHyph end

    local CreDocument = {}
    function CreDocument:new(o)
        o = o or {}
        setmetatable(o, { __index = self })
        return o
    end
    function CreDocument:setPageMargins(left, top, right, bottom)
        self._margins = { left = left, top = top, right = right, bottom = bottom }
        table.insert(state.margin_calls, {
            left = left,
            top = top,
            right = right,
            bottom = bottom,
        })
    end
    function CreDocument:getPageMargins()
        return self._margins or { left = 0, top = 0, right = 0, bottom = 0 }
    end
    function CreDocument:getHeaderHeight()
        return self._header_height or 0
    end
    package.preload["document/credocument"] = function() return CreDocument end

    local ReaderDogear = {}
    function ReaderDogear:new(o)
        o = o or {}
        o.dogear_size = o.dogear_size or 44
        o.dogear_y_offset = o.dogear_y_offset or 0
        o.top_pad = o.top_pad or { width = o.dogear_y_offset }
        o.vgroup = o.vgroup or {
            reset_count = 0,
            resetLayout = function(vg)
                vg.reset_count = vg.reset_count + 1
            end,
        }
        o[1] = o[1] or { dimen = { h = o.dogear_y_offset + o.dogear_size } }
        setmetatable(o, { __index = self })
        return o
    end
    function ReaderDogear:updateDogearOffset()
        if not self.ui.rolling then
            return
        end
        self.dogear_y_offset = 0
        if self.view.view_mode == "page" then
            self.dogear_y_offset = self.ui.document:getHeaderHeight()
        end
        if self[1] then
            self[1].dimen.h = self.dogear_y_offset + self.dogear_size
            self.top_pad.width = self.dogear_y_offset
            self.vgroup:resetLayout()
        end
    end
    package.preload["apps/reader/modules/readerdogear"] = function() return ReaderDogear end

    local BookInfoManager = {
        getSetting = function(_, k)
            return state.bookinfo_settings[k]
        end,
    }
    package.preload["bookinfomanager"] = function() return BookInfoManager end

    package.preload["listmenu"] = function()
        local TextWidget = require("ui/widget/textwidget")
        local Font = require("ui/font")
        local ListMenuItem = {}
        function ListMenuItem:new(o)
            o = o or {}
            setmetatable(o, { __index = self })
            return o
        end
        function ListMenuItem:free()
            if self._wright_items then
                for _, w in ipairs(self._wright_items) do
                    w:free()
                end
                self._wright_items = nil
            end
            if self._dir_widget then
                self._dir_widget:free()
                self._dir_widget = nil
            end
        end
        function ListMenuItem:update()
            self:free()
            local is_file = self.entry and (self.entry.is_file or self.entry.file)
            if not is_file then
                self._dir_widget = TextWidget:new{
                    text = self.mandatory or "",
                    face = Font:getFace("infont", 14),
                }
                self._wright_items = { self._dir_widget }
                self._wright_width = self._dir_widget:getSize().w
                return
            end
            if self.entry._fail_update then
                error("simulated ListMenuItem:update failure")
            end
            self.bookinfo_found = not self.entry._bookinfo_not_found
            local wright_items = {}
            if not BookInfoManager:getSetting("hide_file_info") then
                local fileinfo_str
                if self.entry._empty_fileinfo then
                    fileinfo_str = ""
                else
                    local filetype = (self.entry.path or self.entry.file or ""):match("%.([^./]+)$") or ""
                    fileinfo_str = filetype .. "  " .. (self.mandatory or "")
                end
                local wfileinfo = TextWidget:new{
                    text = fileinfo_str,
                    face = Font:getFace("cfont", 14),
                }
                table.insert(wright_items, wfileinfo)
            end
            if not BookInfoManager:getSetting("hide_page_info") then
                local wpageinfo = TextWidget:new{
                    text = self.entry._pages_str or "",
                    face = Font:getFace("cfont", 14),
                }
                table.insert(wright_items, wpageinfo)
            end
            local wright_width = 0
            for _, w in ipairs(wright_items) do
                wright_width = math.max(wright_width, w:getSize().w)
            end
            self._wright_items = wright_items
            self._wright_width = wright_width
        end

        local ListMenu = {}
        function ListMenu._updateItemsBuildUI(menu)
            local item = ListMenuItem:new{
                entry = menu.entry,
                mandatory = menu.entry and menu.entry.mandatory,
            }
            item:update()
            return item
        end
        return ListMenu
    end

    return state
end

function M.triggerPluginPatch(plugin_name, plugin)
    local funcs = M.state.plugin_patch_funcs[plugin_name]
    if funcs then
        for _, fn in ipairs(funcs) do
            fn(plugin or { name = plugin_name })
        end
    end
end

function M.advanceTime(sec)
    local target = M.state.now_us + math.floor(sec * 1000000 + 0.5)
    while #M.state.tasks > 0 and M.state.tasks[1].when_us <= target do
        local task = table.remove(M.state.tasks, 1)
        M.state.now_us = task.when_us
        task.fn(unpack(task.args))
    end
    M.state.now_us = target
end

function M.loadPatch(filename)
    return dofile(M.REPO_ROOT .. "/" .. filename)
end

return M
