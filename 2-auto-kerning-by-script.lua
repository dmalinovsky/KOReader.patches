local ReaderFont = require("apps/reader/modules/readerfont")

local byte = string.byte

local KERNING_GOOD = 2
local KERNING_BEST = 3
local PER_CHUNK_CAP = 200
local TOTAL_TARGET = 600
local MAX_EPUB_FRAGMENTS = 12
local MAX_FB2_SECTIONS = 5
local MAX_PARAGRAPHS = 10
local PROP_KEYS = { "title", "description", "authors" }

local function countLetters(text, cyr, other, limit)
    local i = 1
    local len = #text
    while i <= len and cyr + other < limit do
        local b1 = byte(text, i)
        if b1 < 0x80 then
            if (b1 >= 0x41 and b1 <= 0x5A) or (b1 >= 0x61 and b1 <= 0x7A) then
                other = other + 1
            end
            i = i + 1
        elseif b1 >= 0xC2 and b1 <= 0xDF then
            local b2 = byte(text, i + 1)
            if b2 then
                if (b1 >= 0xD0 and b1 <= 0xD3) or (b1 == 0xD4 and b2 <= 0xAF) then
                    -- U+0400..U+04FF (Cyrillic) and U+0500..U+052F (Cyrillic Supplement)
                    cyr = cyr + 1
                elseif b1 == 0xC3 then
                    -- Skip U+00D7 (multiplication) and U+00F7 (division)
                    if b2 ~= 0x97 and b2 ~= 0xB7 then
                        other = other + 1
                    end
                elseif b1 >= 0xC4 and b1 ~= 0xCC and not (b1 == 0xCD and b2 <= 0xAF) then
                    -- Skip U+0300..U+036F (Combining Diacritical Marks, e.g. Russian stress U+0301)
                    other = other + 1
                end
            end
            i = i + 2
        elseif b1 >= 0xE0 and b1 <= 0xEF then
            if i + 2 <= len then
                local b2 = byte(text, i + 1)
                -- Skip General Punctuation/Symbols (U+2000..U+2FFF) and CJK punctuation (U+3000..U+303F)
                if b1 ~= 0xE2 and not (b1 == 0xE3 and b2 == 0x80) then
                    other = other + 1
                end
            end
            i = i + 3
        elseif b1 >= 0xF0 and b1 <= 0xF4 then
            i = i + 4
        else
            i = i + 1
        end
    end
    return cyr, other
end

local function sampleParagraphs(doc, prefix, limit)
    local cyr, other = 0, 0
    for i = 1, MAX_PARAGRAPHS do
        local text = doc:getTextFromXPointer(prefix .. "/p[" .. i .. "]")
        if not text then
            break
        end
        cyr, other = countLetters(text, cyr, other, limit)
        if cyr + other >= limit then
            break
        end
    end
    return cyr, other
end

local function sampleDocument(doc)
    local cyr, other = 0, 0

    -- 1. EPUB / CHM spine fragments
    for f = 1, MAX_EPUB_FRAGMENTS do
        local frag = "/body/DocFragment[" .. f .. "]"
        local bp = frag .. "/body"
        local c, o = sampleParagraphs(doc, bp, PER_CHUNK_CAP)
        if c + o == 0 then
            local text = doc:getTextFromXPointer(bp)
            if not text then
                if not doc:getTextFromXPointer(frag) then
                    break
                end
            else
                c, o = countLetters(text, 0, 0, PER_CHUNK_CAP)
            end
        end
        cyr, other = cyr + c, other + o
        if cyr + other >= TOTAL_TARGET then
            return cyr, other
        end
    end
    if cyr + other > 0 then
        return cyr, other
    end

    -- 2. FB2 / FB3 / TXT / RTF / DOC / ODT
    local fb2_parent = "/FictionBook/body"
    if doc:getTextFromXPointer("/FictionBook/body/section[1]/section[1]/p[1]") then
        fb2_parent = "/FictionBook/body/section[1]"
    end
    for s = 1, MAX_FB2_SECTIONS do
        local sp = fb2_parent .. "/section[" .. s .. "]"
        local c, o = sampleParagraphs(doc, sp, PER_CHUNK_CAP)
        if c + o == 0 then
            local text = doc:getTextFromXPointer(sp)
            if not text then
                break
            end
            c, o = countLetters(text, 0, 0, PER_CHUNK_CAP)
        end
        cyr, other = cyr + c, other + o
        if cyr + other >= TOTAL_TARGET then
            return cyr, other
        end
    end
    if cyr + other == 0 then
        cyr, other = sampleParagraphs(doc, "/FictionBook/body", TOTAL_TARGET)
    end
    if cyr + other > 0 then
        return cyr, other
    end

    -- 3. HTML / MOBI fallback
    cyr, other = sampleParagraphs(doc, "/html/body", TOTAL_TARGET)
    if cyr + other == 0 then
        cyr, other = sampleParagraphs(doc, "/body", TOTAL_TARGET)
    end
    if cyr + other == 0 then
        local text = doc:getTextFromXPointer("/html/body")
        if text then
            cyr, other = countLetters(text, 0, 0, TOTAL_TARGET)
        end
    end

    -- 4. Metadata last-resort fallback
    if cyr + other == 0 then
        local props = doc:getProps()
        for i = 1, #PROP_KEYS do
            local val = props[PROP_KEYS[i]]
            if val then
                cyr, other = countLetters(val, cyr, other, TOTAL_TARGET)
            end
        end
    end

    return cyr, other
end

local orig_onPreRenderDocument = ReaderFont.onPreRenderDocument
function ReaderFont:onPreRenderDocument(config)
    local res
    if orig_onPreRenderDocument then
        res = orig_onPreRenderDocument(self, config)
    end
    if config:readSetting("copt_font_kerning") ~= nil then
        return res
    end
    local doc = self.ui.document
    local cyr, other = sampleDocument(doc)
    local target = cyr > other and KERNING_GOOD or KERNING_BEST
    if self.configurable.font_kerning ~= target then
        self.configurable.font_kerning = target
        doc:setFontKerning(target)
    end
    return res
end
