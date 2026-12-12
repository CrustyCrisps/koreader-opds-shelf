--[[
Get Books: a cover shelf with a persistent search bar, two labelled rows
(Newest and Random), disk caching for feed entries and artwork, and an offline
notice. Renders from cache first; the network is only touched for stale data or
missing covers, one image at a time, never before the first paint.

Feeds are parsed here rather than through OPDSBrowser so the entry carries the
download link, the author and the cover in one consistent shape.
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputDialog = require("ui/widget/inputdialog")
local InputContainer = require("ui/widget/container/inputcontainer")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local http = require("socket.http")
local lfs = require("libs/libkoreader-lfs")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local md5 = require("ffi/sha2").md5
local _ = require("gettext")

local LOG = "/mnt/us/opds-shelf.log"
local BOOKS = "/mnt/us/books"
local CACHE = DataStorage:getDataDir() .. "/cache/getbooks"
local COVER_DIR = CACHE .. "/covers"
local FEED_DIR = CACHE .. "/feeds"
local COVER_TTL = 30 * 24 * 60 * 60
local FEED_TTL = 24 * 60 * 60
local MARGIN = 8
local GAP = 6
local COLS = 4

local function log(msg)
    local fh = io.open(LOG, "a")
    if fh then
        fh:write(os.date("%Y-%m-%d %H:%M:%S ") .. "shelf: " .. tostring(msg) .. "\n")
        fh:close()
    end
end

local function ensureDir(path)
    if not lfs.attributes(path) then os.execute("mkdir -p " .. path) end
end

-- UTF-8 encoder for numeric entities above ASCII, e.g. &#8212;
local function utf8_char(cp)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    end
    if cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
    return string.char(0xF0 + math.floor(cp / 0x40000),
        0x80 + math.floor(cp / 0x1000) % 0x40,
        0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

local NAMED = {
    nbsp = " ", mdash = "\226\128\148", ndash = "\226\128\147",
    hellip = "\226\128\166", lsquo = "\226\128\152", rsquo = "\226\128\153",
    ldquo = "\226\128\156", rdquo = "\226\128\157", deg = "\194\176",
    pound = "\194\163", euro = "\226\130\172", copy = "\194\169",
}

local function unescape_once(s)
    s = s:gsub("&#(%d+);", function(n) return utf8_char(tonumber(n) or 63) end)
    s = s:gsub("&#[xX](%x+);", function(h) return utf8_char(tonumber(h, 16) or 63) end)
    s = s:gsub("&(%a+);", function(name)
        if NAMED[name] then return NAMED[name] end
        if name == "lt" then return "<" end
        if name == "gt" then return ">" end
        if name == "quot" then return '"' end
        if name == "apos" then return "'" end
        if name == "amp" then return "&" end
        return nil
    end)
    return s
end

-- Calibre-Web double-escapes some fields, so decode until it stops changing
local function unescape(s)
    for _ = 1, 3 do
        local before = s
        s = unescape_once(s)
        if s == before then break end
    end
    return s
end

local function shortTitle(t)
    t = tostring(t or "?")
    if #t > 44 then t = t:sub(1, 42) .. "..." end
    return t
end

local function sanitise(name)
    name = name:gsub("[/\\:*?\"<>|]", "_")
    name = name:gsub("^%s+", ""):gsub("%s+$", "")
    if #name > 90 then name = name:sub(1, 90) end
    return name
end

-- Feed parsing
-- Calibre-Web entries: <title>, <author><name>, and link tags carrying the
-- thumbnail href before its rel, plus the acquisition href before its rel.
local function parseItems(xml, origin)
    local items = {}
    for entry in xml:gmatch("<entry>(.-)</entry>") do
        local title = entry:match("<title>(.-)</title>")
        local author = entry:match("<author>%s*<name>(.-)</name>")
        local pub = entry:match("<publisher>%s*<name>(.-)</name>")
        local body = entry:match("<content[^>]*>(.-)</content>")
        local summary = ""
        if body then
            summary = body:gsub("<br%s*/?>", "\n")
            summary = unescape(summary:gsub("<[^>]->", " "))
            summary = summary:gsub("[ \t]+", " ")
                :gsub(" *\n *", "\n"):gsub("\n+", "\n")
                :gsub("^%s+", ""):gsub("%s+$", "")
        end
        local image = entry:match('href="([^"]+)"%s*rel="http://opds%-spec%.org/image/thumbnail"')
            or entry:match('href="([^"]+)"%s*rel="http://opds%-spec%.org/image"')
        -- acquisitions look like: <link rel=".../acquisition" href="/opds/download/1/epub/"
        --   length="..." title="EPUB" type="application/epub+zip"/> so the rel
        --   must be matched first and the href taken after it
        local acqs = {}
        for href in entry:gmatch('rel="http://opds%-spec%.org/acquisition"%s*href="([^"]+)"') do
            acqs[#acqs + 1] = href
        end
        local acq
        for _idx, h in ipairs(acqs) do
            if h:find("/epub/") then acq = h break end
        end
        if not acq then
            for _idx, h in ipairs(acqs) do
                if h:find("/kepub/") then acq = h break end
            end
        end
        if not acq then acq = acqs[1] end
        if title and title ~= "" then
            items[#items + 1] = {
                title = unescape(title),
                author = author and unescape(author) or "",
                image = image and (origin .. image) or "",
                url = acq and (origin .. acq) or "",
                publisher = pub and unescape(pub) or "",
                summary = summary,
            }
        end
    end
    return items
end

-- Feed cache, a returnable Lua table so loading needs no parser
local function feedPath(url)
    return FEED_DIR .. "/" .. md5(url) .. ".lua"
end

local function saveFeed(url, items)
    ensureDir(FEED_DIR)
    local fh = io.open(feedPath(url), "w")
    if not fh then return end
    fh:write("return {\n  ts = " .. os.time() .. ",\n  items = {\n")
    for _idx, it in ipairs(items) do
        fh:write(string.format(
            "    { title=%q, author=%q, url=%q, image=%q, publisher=%q, summary=%q },\n",
            tostring(it.title or ""), tostring(it.author or ""),
            tostring(it.url or ""), tostring(it.image or ""),
            tostring(it.publisher or ""), tostring(it.summary or "")))
    end
    fh:write("  },\n}\n")
    fh:close()
end

local function loadFeed(url)
    local path = feedPath(url)
    if not lfs.attributes(path) then return nil end
    local chunk = loadfile(path)
    if not chunk then return nil end
    local ok, data = pcall(chunk)
    if not ok or type(data) ~= "table" or type(data.items) ~= "table" then return nil end
    return data
end

-- Covers
local function coverPath(url)
    return COVER_DIR .. "/" .. md5(url) .. ".jpg"
end

local function usableCover(path)
    local attr = lfs.attributes(path)
    if not attr or (attr.size or 0) < 1024 then return false end
    local fh = io.open(path, "rb")
    if not fh then return false end
    local magic = fh:read(2)
    fh:close()
    return magic == "\255\216"
end

local function coverAge(path)
    local attr = lfs.attributes(path)
    if not attr or not attr.modification then return nil end
    return os.time() - attr.modification
end

-- A tappable cover with a caption
local Cell = InputContainer:extend{}
function Cell:init()
    self.dimen = Geom:new{ w = self.cell_w, h = self.cell_h }
    self.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    self:update()
end
function Cell:update()
    local img
    local path = self.cover_url and coverPath(self.cover_url)
    if path and usableCover(path) then
        -- scale_factor nil + width/height means "resize to this box", which is
        -- the only form that enlarges a small source as well as shrinking a big one
        local ok, widget = pcall(ImageWidget.new, ImageWidget, {
            file = path, width = self.cell_w, height = self.cover_h,
        })
        if ok and widget then
            -- "best fit" never enlarges, so a small source stays small; measure
            -- and re-render at a scale that actually fills the cell
            local sz = widget:getSize()
            if sz and sz.h and sz.h > 0 and sz.h < self.cover_h - 2 and sz.w > 0 then
                local ratio = math.min(self.cell_w / sz.w, self.cover_h / sz.h)
                local ok2, blown = pcall(ImageWidget.new, ImageWidget, {
                    file = path, scale_factor = ratio,
                })
                if ok2 and blown then widget = blown end
            end
            img = widget
        end
    end
    if not img then
        -- an outlined box keeps the grid even when a book has no artwork
        img = FrameContainer:new{
            width = self.cell_w, height = self.cover_h,
            dimen = Geom:new{ w = self.cell_w, h = self.cover_h },
            margin = 0, padding = 0, bordersize = 1,
            background = Blitbuffer.COLOR_WHITE,
            TextWidget:new{ text = "", face = Font:getFace("cfont", 10) },
        }
    end
    self[1] = VerticalGroup:new{
        align = "center",
        img,
        VerticalSpan:new{ width = 3 },
        TextWidget:new{
            text = shortTitle(self.title),
            face = Font:getFace("cfont", 9),
            max_width = self.cell_w,
        },
    }
end
function Cell:onTap()
    if self.callback then self.callback() end
    return true
end


-- Capsule search bar: rounded ends, hairline border, magnifier glyph, grey hint.
local SearchBar = InputContainer:extend{}
function SearchBar:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    local hint = self.hint or _("Search title or author")
    local row = HorizontalGroup:new{ align = "center" }
    local glyph_w = 0
    local ok, icon = pcall(function()
        return require("ui/widget/iconwidget"):new{
            file = "resources/icons/mdlight/appbar.search.svg",
            width = 15, height = 15,
        }
    end)
    if ok and icon then
        row[#row + 1] = icon
        row[#row + 1] = HorizontalSpan:new{ width = 8 }
        glyph_w = 23
    end
    row[#row + 1] = TextWidget:new{
        text = hint,
        face = Font:getFace("cfont", 14),
    }
    self[1] = FrameContainer:new{
        margin = 0, padding = 0, bordersize = 1,
        radius = math.floor(self.height / 2),
        background = Blitbuffer.COLOR_WHITE,
        width = self.width, height = self.height,
        CenterContainer:new{
            dimen = Geom:new{ w = self.width - 2, h = self.height - 2 },
            row,
        },
    }
end
function SearchBar:onTap()
    if self.callback then self.callback() end
    return true
end

-- Rounded pill around a plain button, as SimpleUI draws its chips.
-- A capsule button: a Button paints its own square border, which hides the
-- rounding, so the chip is drawn here and the tap handled by the container.
local Pill = InputContainer:extend{}
function Pill:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    self[1] = FrameContainer:new{
        margin = 0, padding = 0, bordersize = 1,
        radius = math.floor(self.height / 2),
        background = Blitbuffer.COLOR_WHITE,
        width = self.width, height = self.height,
        CenterContainer:new{
            dimen = Geom:new{ w = self.width - 2, h = self.height - 2 },
            TextWidget:new{ text = self.label, face = Font:getFace("cfont", 13) },
        },
    }
end
function Pill:onTap()
    if self.callback then self.callback() end
    return true
end

local function pill(label, callback)
    return Pill:new{
        width = #label * 9 + 26, height = 32,
        label = label, callback = callback,
    }
end

-- Section label pinned to the left of the full width.
local function sectionLabel(text, total_w)
    -- a trailing span pins the label to the left edge; text width is estimated
    -- because TextWidget only measures itself when it paints
    return FrameContainer:new{
        margin = 0, padding = 0, bordersize = 0, width = total_w,
        HorizontalGroup:new{
            align = "center",
            TextWidget:new{ text = text, face = Font:getFace("cfont", 13), bold = true },
            HorizontalSpan:new{ width = math.max(0, total_w - #text * 9) },
        },
    }
end


-- Wraps any widget in a tap target, for headers that link somewhere.
local TapArea = InputContainer:extend{}
function TapArea:init()
    self.dimen = Geom:new{ w = self.width or 100, h = self.height or 20 }
    self.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    if self.child then self[#self + 1] = self.child end
end
function TapArea:onTap()
    if self.callback then self.callback() end
    return true
end

-- Shelf header: left label that opens the shelf, right capsule action.
local function shelfHeader(label, total_w, on_open, action_label, action_cb)
    local label_w = #label * 9 + 6
    local pill_w = #action_label * 9 + 26
    local fill = math.max(4, total_w - label_w - pill_w - 10)
    local group = HorizontalGroup:new{
        align = "center",
        TapArea:new{
            width = label_w, height = 22,
            child = TextWidget:new{
                text = label, face = Font:getFace("cfont", 13), bold = true,
            },
            callback = on_open,
        },
        HorizontalSpan:new{ width = fill },
        pill(action_label, action_cb),
    }
    return FrameContainer:new{
        margin = 0, padding = 0, bordersize = 0, width = total_w,
        group,
    }
end

-- The screen
local Shelf = InputContainer:extend{ name = "calibre_shelf" }

local FEEDS = {
    { key = "newest", label = _("Newest"), path = "new", action = "refresh" },
    { key = "rated", label = _("Top rated"), path = "rated", action = "refresh" },
    { key = "random", label = _("Random"), path = "discover", action = "shuffle" },
}

function Shelf:init()
    local screen = Device.screen
    self.dimen = Geom:new{ w = screen:getWidth(), h = screen:getHeight() }
    ensureDir(COVER_DIR)
    ensureDir(FEED_DIR)
    self.server = self:findServer()
    if not self.server then
        UIManager:show(Notification:new{ text = _("No calibre catalogue configured") })
        return
    end
    self.base = self.server.url
    if not self.base:match("/$") then self.base = self.base .. "/" end
    self.origin = self.base:gsub("/opds/$", "")
    self.user = self.server.username
    self.pass = self.server.password
    self.online = NetworkMgr:isConnected()
    log("open, online=" .. tostring(self.online) .. ", origin=" .. self.origin)
    self:render()
    -- whatever is underneath (SimpleUI's home or the file manager) can finish a
    -- paint after we appear, so re-assert the whole screen once
    UIManager:scheduleIn(1.2, function() UIManager:setDirty(self, "full") end)
    UIManager:scheduleIn(0.4, function() self:backgroundWork() end)
end

function Shelf:findServer()
    local sfile = LuaSettings:open(DataStorage:getSettingsDir() .. "/opds.lua")
    local servers = sfile:readSetting("servers", {}) or {}
    local lan, online
    for _idx, s in ipairs(servers) do
        local title = (s.title or ""):lower()
        if title:find("calibre") then
            if (s.url or ""):find("^http://") then lan = s end
            if (s.url or ""):find("^https://") then online = s end
        end
    end
    if lan then
        local probe = lan.url
        if not probe:match("/$") then probe = probe .. "/" end
        socketutil:set_timeout(2, 4)
        local pok, res, code = pcall(http.request, { url = probe, method = "HEAD",
            user = lan.username, password = lan.password })
        socketutil:reset_timeout()
        if pok and res and code and code < 400 then
            log("LAN catalogue answered")
            return lan
        end
        log("LAN catalogue silent, falling back")
    end
    return online
end

function Shelf:rowsFromCache()
    local out = {}
    for _idx, def in ipairs(FEEDS) do
        local url = self.base .. def.path
        local data = loadFeed(url)
        local items = data and data.items or {}
        local shown = {}
        if def.key == "random" then
            local pool = {}
            for i = 1, #items do pool[i] = items[i] end
            for _pick = 1, math.min(COLS, #pool) do
                shown[#shown + 1] = table.remove(pool, math.random(#pool))
            end
        else
            for i = 1, math.min(COLS, #items) do shown[#shown + 1] = items[i] end
        end
        out[#out + 1] = {
            def = def, url = url, items = shown, all = items,
            stale = (not data) or (os.time() - (data.ts or 0) > FEED_TTL),
        }
    end
    return out
end

-- In-page search -------------------------------------------------------------
local PER_PAGE = 8

function Shelf:escapeTerm(term)
    return (term:gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

function Shelf:openSearchDialog()
    if not NetworkMgr:isConnected() then
        UIManager:show(Notification:new{ text = _("No Wi-Fi, cannot search") })
        return
    end
    local dialog
    dialog = InputDialog:new{
        title = _("Search calibre"),
        input = self.query or "",
        input_hint = _("title or author"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function()
                UIManager:close(dialog)
            end },
            { text = _("Search"), is_highlighted = true, callback = function()
                local term = dialog:getInputText()
                UIManager:close(dialog)
                self:doSearch(term)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Shelf:doSearch(term)
    term = tostring(term or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if term == "" then return end
    self.query = term
    self.page = 1
    UIManager:show(Notification:new{ text = _("Searching") })
    local items = self:fetchFeedItems(self.base .. "search/" .. self:escapeTerm(term))
    if not items or #items == 0 then
        UIManager:show(Notification:new{ text = _("No results for ") .. term })
        self.mode = "search"
        self.results = {}
        self:redraw()
        return
    end
    self.mode = "search"
    self.results = items
    log(string.format("search %q -> %d items, first url=%s", term, #items,
        tostring(items[1] and items[1].url)))
    self:redraw()
    self:queueCovers()
end

function Shelf:renderSearch()
    local w = self.dimen.w
    local cell_w = math.floor((w - MARGIN * 2 - GAP * (COLS - 1)) / COLS)
    local cover_h = math.floor(cell_w * 1.45)
    local results = self.results or {}
    local pages = math.max(1, math.ceil(#results / PER_PAGE))
    self.page = math.min(math.max(1, self.page or 1), pages)
    local from = (self.page - 1) * PER_PAGE + 1

    local content = VerticalGroup:new{ align = "center" }
    content[#content + 1] = VerticalSpan:new{ width = 18 }
    content[#content + 1] = SearchBar:new{
        width = w - MARGIN * 2, height = 36, hint = self.query,
        callback = function() self:openSearchDialog() end,
    }

    local label
    if #results == 0 then
        label = _("No results")
    elseif #results == 1 then
        label = _("1 result for ") .. self.query
    else
        label = string.format(_("%d results for"), #results) .. " " .. self.query
    end
    content[#content + 1] = VerticalSpan:new{ width = 14 }
    content[#content + 1] = sectionLabel(label, w - MARGIN * 2)
    content[#content + 1] = VerticalSpan:new{ width = 6 }

    self.cells = {}
    for rowi = 0, 1 do
        local grid = HorizontalGroup:new{ align = "top" }
        local any = false
        local row_start = from + rowi * COLS
        if not results[row_start] then break end
        for coli = 0, COLS - 1 do
            local idx = row_start + coli
            local item = results[idx]
            if item then
                any = true
                local cell = Cell:new{
                    cell_w = cell_w, cell_h = cover_h + 26, cover_h = cover_h,
                    title = item.title,
                    cover_url = (item.image ~= "" and item.image) or nil,
                    callback = function() self:showDetail(item) end,
                }
                self.cells[#self.cells + 1] = cell
                grid[#grid + 1] = cell
            else
                grid[#grid + 1] = FrameContainer:new{
                    margin = 0, padding = 0, bordersize = 0,
                    width = cell_w, height = cover_h + 26,
                    dimen = Geom:new{ w = cell_w, h = cover_h + 26 },
                    TextWidget:new{ text = "", face = Font:getFace("cfont", 9) },
                }
            end
            if coli < COLS - 1 then grid[#grid + 1] = HorizontalSpan:new{ width = GAP } end
        end
        content[#content + 1] = grid
        if rowi == 0 then content[#content + 1] = VerticalSpan:new{ width = 10 } end
        if not any and rowi == 1 then break end
    end

    content[#content + 1] = VerticalSpan:new{ width = 12 }
    local pager = HorizontalGroup:new{ align = "center" }
    pager[#pager + 1] = pill(_("Back"), function()
        self.mode = "browse"
        self.results = nil
        self:redraw()
    end)
    if pages > 1 then
        pager[#pager + 1] = HorizontalSpan:new{ width = 14 }
        pager[#pager + 1] = pill(_("Prev"), function()
            if self.page > 1 then self.page = self.page - 1 self:redraw() end
        end)
        pager[#pager + 1] = HorizontalSpan:new{ width = 8 }
        pager[#pager + 1] = TextWidget:new{
            text = string.format("%d/%d", self.page, pages),
            face = Font:getFace("cfont", 12),
        }
        pager[#pager + 1] = HorizontalSpan:new{ width = 8 }
        pager[#pager + 1] = pill(_("Next"), function()
            if self.page < pages then self.page = self.page + 1 self:redraw() end
        end)
    end
    content[#content + 1] = pager

    self[1] = FrameContainer:new{
        margin = 0, padding = MARGIN, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        width = self.dimen.w, height = self.dimen.h,
        content,
    }
end

-- A shelf on its own page, all of its books, paged.
function Shelf:openShelfPage(key)
    local rows = self:rowsFromCache()
    for _idx, row in ipairs(rows) do
        if row.def.key == key then
            self.shelf_items = row.all
            self.shelf_label = row.def.label
            self.shelf_key = key
        end
    end
    self.page = 1
    self.mode = "shelf"
    self:redraw()
    self:queueCovers()
end

function Shelf:renderShelf()
    local w = self.dimen.w
    local cell_w = math.floor((w - MARGIN * 2 - GAP * (COLS - 1)) / COLS)
    local rows_per_page = 3
    local per = COLS * rows_per_page
    local items = self.shelf_items or {}
    local pages = math.max(1, math.ceil(#items / per))
    self.page = math.min(math.max(1, self.page or 1), pages)
    local from = (self.page - 1) * per + 1

    -- shrink the covers so three rows plus chrome fit the panel
    local chrome = 172  -- measured: everything on the page except the three cover rows
    local row_space = math.floor((self.dimen.h - MARGIN * 2 - chrome) / rows_per_page)
    local cover_h = math.max(90, math.min(math.floor(cell_w * 1.45), row_space - 32))

    local content = VerticalGroup:new{ align = "center" }
    content[#content + 1] = VerticalSpan:new{ width = 12 }
    content[#content + 1] = SearchBar:new{
        width = w - MARGIN * 2, height = 36,
        callback = function() self:openSearchDialog() end,
    }
    content[#content + 1] = VerticalSpan:new{ width = 14 }
    content[#content + 1] = shelfHeader(
        self.shelf_label or _("Shelf"), w - MARGIN * 2,
        function() self.mode = "browse" self.shelf_items = nil self:redraw() end,
        _("Back"), function() self.mode = "browse" self.shelf_items = nil self:redraw() end)
    content[#content + 1] = VerticalSpan:new{ width = 8 }

    self.cells = {}
    for rowi = 0, rows_per_page - 1 do
        local row_start = from + rowi * COLS
        if not items[row_start] then break end
        local grid = HorizontalGroup:new{ align = "top" }
        for coli = 0, COLS - 1 do
            local item = items[row_start + coli]
            if item then
                local cell = Cell:new{
                    cell_w = cell_w, cell_h = cover_h + 26, cover_h = cover_h,
                    title = item.title,
                    cover_url = (item.image ~= "" and item.image) or nil,
                    callback = function() self:showDetail(item) end,
                }
                self.cells[#self.cells + 1] = cell
                grid[#grid + 1] = cell
            else
                grid[#grid + 1] = FrameContainer:new{
                    margin = 0, padding = 0, bordersize = 0,
                    width = cell_w, height = cover_h + 26,
                    dimen = Geom:new{ w = cell_w, h = cover_h + 26 },
                    TextWidget:new{ text = "", face = Font:getFace("cfont", 9) },
                }
            end
            if coli < COLS - 1 then grid[#grid + 1] = HorizontalSpan:new{ width = GAP } end
        end
        content[#content + 1] = grid
        if items[from + (rowi + 1) * COLS] then
            content[#content + 1] = VerticalSpan:new{ width = 8 }
        end
    end

    if pages > 1 then
        content[#content + 1] = VerticalSpan:new{ width = 8 }
        local pager = HorizontalGroup:new{ align = "center" }
        pager[#pager + 1] = pill(_("Prev"), function()
            if self.page > 1 then self.page = self.page - 1 self:redraw() end
        end)
        pager[#pager + 1] = HorizontalSpan:new{ width = 10 }
        pager[#pager + 1] = TextWidget:new{
            text = string.format("%d/%d", self.page, pages),
            face = Font:getFace("cfont", 12),
        }
        pager[#pager + 1] = HorizontalSpan:new{ width = 10 }
        pager[#pager + 1] = pill(_("Next"), function()
            if self.page < pages then self.page = self.page + 1 self:redraw() end
        end)
        content[#content + 1] = pager
    end

    self[1] = FrameContainer:new{
        margin = 0, padding = MARGIN, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        width = self.dimen.w, height = self.dimen.h,
        content,
    }
end

-- Calibre-Web puts metadata in the same block as the description, one <br/> per
-- line: "TAGS: ..." then the prose. Split them so the sheet can show the labels
-- small and the description as the body.
local function splitSummary(summary)
    local meta, body = {}, {}
    for line in (tostring(summary) .. "\n"):gmatch("(.-)\n") do
        if not line:match("%S") then
            -- skip blanks
        elseif line:match("^%u[%u%s]-:") then
            if not line:match("^RATING") then meta[#meta + 1] = line end
        else
            body[#body + 1] = line
        end
    end
    return meta, table.concat(body, "\n")
end

-- Book sheet: cover on the left, blurb on the right, actions along the bottom.
-- The blurb pane takes the height its text needs, so a one line description and
-- a ten paragraph one both fit without a page of empty space.
function Shelf:showDetail(item)
    log("detail: open " .. tostring(item and item.title))
    local holder
    local w, h = self.dimen.w, self.dimen.h
    local panel_w = math.min(560, w - 24)
    local inner_w = panel_w - 26
    local cover_w = math.min(140, math.floor(inner_w * 0.33))
    local gap = 12
    local right_w = inner_w - cover_w - gap
    local room = math.max(90, h - 240)

    local right = VerticalGroup:new{ align = "left" }
    right[#right + 1] = TextWidget:new{
        text = item.title or "", face = Font:getFace("cfont", 15), bold = true,
        max_width = right_w,
    }
    if (item.author or "") ~= "" then
        right[#right + 1] = VerticalSpan:new{ width = 3 }
        right[#right + 1] = TextWidget:new{
            text = item.author, face = Font:getFace("cfont", 12), max_width = right_w,
        }
    end
    if (item.publisher or "") ~= "" then
        right[#right + 1] = VerticalSpan:new{ width = 2 }
        right[#right + 1] = TextWidget:new{
            text = item.publisher, face = Font:getFace("cfont", 10), max_width = right_w,
        }
    end

    local meta, blurb = splitSummary(item.summary or "")
    for _, line in ipairs(meta) do
        right[#right + 1] = VerticalSpan:new{ width = 2 }
        right[#right + 1] = TextWidget:new{
            text = line, face = Font:getFace("cfont", 9), max_width = right_w,
        }
    end
    if blurb == "" then blurb = _("No description in the catalogue.") end
    right[#right + 1] = VerticalSpan:new{ width = 6 }

    -- Draw the description at its measured height when it fits, and in a
    -- scrolling pane the size of the room available when it does not.
    local measured, wanted
    pcall(function()
        local TextBoxWidget = require("ui/widget/textboxwidget")
        local box = TextBoxWidget:new{
            text = blurb, face = Font:getFace("cfont", 11), width = right_w,
        }
        local sz = box:getSize()
        if sz and sz.h and sz.h > 0 then measured, wanted = box, sz.h end
    end)

    if measured and wanted <= room then
        right[#right + 1] = measured
    else
        local per_line = math.max(18, math.floor(right_w / 6.1))
        local blurb_h = math.min(room, math.max(60, wanted or (math.ceil(#blurb / per_line) * 17 + 18)))
        local scrolled = false
        pcall(function()
            local ScrollTextWidget = require("ui/widget/scrolltextwidget")
            right[#right + 1] = ScrollTextWidget:new{
                text = blurb,
                face = Font:getFace("cfont", 11),
                width = right_w,
                height = blurb_h,
                dialog = self,
            }
            scrolled = true
        end)
        if not scrolled then
            right[#right + 1] = TextWidget:new{
                text = blurb:sub(1, 600), face = Font:getFace("cfont", 11),
                max_width = right_w,
            }
        end
    end

    -- The cover is capped to the height of the text column, so a short blurb
    -- does not leave a hole beside a tall cover
    local aspect_h = math.floor(cover_w * 1.45)
    local right_h = aspect_h
    pcall(function()
        local sz = right:getSize()
        if sz and sz.h and sz.h > 0 then right_h = sz.h end
    end)
    local cover_h = math.max(90, math.min(aspect_h, right_h))

    local left = VerticalGroup:new{ align = "center" }
    local path = ((item.image or "") ~= "") and coverPath(item.image) or nil
    if path and usableCover(path) then
        left[#left + 1] = ImageWidget:new{
            file = path, width = cover_w, height = cover_h,
        }
    else
        left[#left + 1] = FrameContainer:new{
            width = cover_w, height = cover_h,
            dimen = Geom:new{ w = cover_w, h = cover_h },
            margin = 0, padding = 0, bordersize = 1,
            background = Blitbuffer.COLOR_WHITE,
            TextWidget:new{ text = "", face = Font:getFace("cfont", 9) },
        }
    end

    local body = HorizontalGroup:new{
        align = "top",
        left,
        HorizontalSpan:new{ width = gap },
        right,
    }

    local actions = HorizontalGroup:new{
        align = "center",
        pill(_("Close"), function() UIManager:close(holder) end),
        HorizontalSpan:new{ width = 14 },
        pill(_("Download"), function()
            UIManager:close(holder)
            self:getBook(item)
        end),
    }

    holder = CenterContainer:new{
        dimen = Geom:new{ w = w, h = h },
        FrameContainer:new{
            margin = 0, padding = 12, bordersize = 2, radius = 8,
            background = Blitbuffer.COLOR_WHITE,
            width = panel_w,
            VerticalGroup:new{
                align = "center",
                body,
                VerticalSpan:new{ width = 10 },
                actions,
            },
        },
    }
    UIManager:show(holder)
    log("detail: shown")
end

function Shelf:render()
    if self.mode == "search" then return self:renderSearch() end
    if self.mode == "shelf" then return self:renderShelf() end
    local rows = self:rowsFromCache()
    local w = self.dimen.w
    local cell_w = math.floor((w - MARGIN * 2 - GAP * (COLS - 1)) / COLS)
    local rows_n = #rows
    -- chrome: top strip, search bar, per-shelf label, footer, and the gaps
    local chrome = 12 + 36 + rows_n * (22 + 4) + 32 + 30  -- + slack so the footer is never clipped
    local avail = self.dimen.h - MARGIN * 2
    local gap = 12
    local row_space = math.floor((avail - chrome - gap * rows_n) / rows_n)
    local cover_h = math.max(90, math.min(math.floor(cell_w * 1.45), row_space - 26))

    local content = VerticalGroup:new{ align = "center" }

    content[#content + 1] = SearchBar:new{
        width = w - MARGIN * 2, height = 36,
        callback = function() self:search() end,
    }

    if not self.online then
        content[#content + 1] = VerticalSpan:new{ width = 4 }
        content[#content + 1] = TextWidget:new{
            text = _("No Wi-Fi. Showing saved covers; search and refresh need a connection."),
            face = Font:getFace("cfont", 10),
            max_width = w - MARGIN * 2,
        }
    end

    self.cells = {}
    for _idx, row in ipairs(rows) do
        content[#content + 1] = VerticalSpan:new{ width = gap }
        local action_label, action_cb
        if row.def.action == "shuffle" then
            action_label, action_cb = _("Shuffle"), function() self:shuffle() end
        else
            action_label, action_cb = _("Refresh"), function() self:refresh() end
        end
        content[#content + 1] = shelfHeader(
            row.def.label, w - MARGIN * 2,
            function() self:openShelfPage(row.def.key) end,
            action_label, action_cb)
        content[#content + 1] = VerticalSpan:new{ width = 6 }
        local grid = HorizontalGroup:new{ align = "top" }
        for i, item in ipairs(row.items) do
            local cell = Cell:new{
                cell_w = cell_w, cell_h = cover_h + 26, cover_h = cover_h,
                title = item.title,
                cover_url = (item.image ~= "" and item.image) or nil,
                callback = function() self:showDetail(item) end,
            }
            self.cells[#self.cells + 1] = cell
            grid[#grid + 1] = cell
            if i < #row.items then grid[#grid + 1] = HorizontalSpan:new{ width = GAP } end
        end
        content[#content + 1] = grid
    end

    -- push the footer to the bottom, estimated rather than measured: asking a
    -- group for its size fixes its offsets, and appending afterwards leaves a
    -- child with no offset, which crashes paintTo
    content[#content + 1] = VerticalSpan:new{ width = gap }
    content[#content + 1] = HorizontalGroup:new{
        align = "center",
        pill(_("Close"), function() UIManager:close(self) end),
    }

    self[1] = FrameContainer:new{
        margin = 0, padding = MARGIN, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        width = self.dimen.w, height = self.dimen.h,
        content,
    }
end

-- Network work, always after a paint
function Shelf:fetchFeedItems(url)
    local chunks = {}
    socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local pok, res, code = pcall(http.request, {
        url = url, sink = ltn12.sink.table(chunks),
        user = self.user, password = self.pass,
    })
    socketutil:reset_timeout()
    if not (pok and res and code == 200) then
        log("feed failed " .. tostring(code) .. " " .. tostring(url))
        return nil
    end
    return parseItems(table.concat(chunks), self.origin)
end

function Shelf:backgroundWork()
    if self.mode == "search" or self.mode == "shelf" then
        self:queueCovers()
        return
    end
    if not self.online then return end
    local needs = false
    for _idx, row in ipairs(self:rowsFromCache()) do
        if row.stale then needs = true end
    end
    if needs then self:fetchFeeds(function() self:redraw() end)
    else self:queueCovers() end
end

function Shelf:fetchFeeds(done)
    local changed = false
    for _idx, def in ipairs(FEEDS) do
        local url = self.base .. def.path
        local data = loadFeed(url)
        if (not data) or (os.time() - (data.ts or 0) > FEED_TTL) then
            local items = self:fetchFeedItems(url)
            if items and #items > 0 then
                saveFeed(url, items)
                log("fetched " .. def.key .. ": " .. #items .. " entries")
                changed = true
            end
        end
    end
    if changed and done then done() end
    self:queueCovers()
end

function Shelf:queueCovers()
    local pending = {}
    for _idx, cell in ipairs(self.cells or {}) do
        local url = cell.cover_url
        if url then
            local path = coverPath(url)
            local age = coverAge(path)
            if (not age) or age > COVER_TTL or (not usableCover(path)) then
                pending[#pending + 1] = cell
            end
        end
    end
    local function step()
        local cell = table.remove(pending, 1)
        if not cell then return end
        if self:downloadFile(cell.cover_url, coverPath(cell.cover_url), true) then
            cell:update()
            UIManager:setDirty(self, "ui")
        end
        UIManager:scheduleIn(0.05, step)
    end
    if #pending > 0 and self.online then UIManager:scheduleIn(0.1, step) end
end

-- Plain transfer. Callers decide what a valid file looks like: an EPUB starts
-- with PK, a cover with a JPEG magic, and only covers get the image check.
function Shelf:downloadFile(url, path, expect_cover)
    local tmp = path .. ".part"
    local f = io.open(tmp, "wb")
    if not f then return false end
    socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local pok, res, code = pcall(http.request, {
        url = url, sink = ltn12.sink.file(f),
        user = self.user, password = self.pass,
    })
    socketutil:reset_timeout()
    pcall(f.close, f)
    local good = pok and res and code == 200
    if good and expect_cover then good = usableCover(tmp) end
    if good then
        os.rename(tmp, path)
        return true
    end
    os.remove(tmp)
    log("download failed code=" .. tostring(code) .. " " .. tostring(url))
    return false
end

-- Tap a cover: pull the EPUB onto the device and tell the user where it went
function Shelf:getBook(item)
    if not NetworkMgr:isConnected() then
        UIManager:show(Notification:new{ text = _("No Wi-Fi, cannot download") })
        return
    end
    if not item.url or item.url == "" then
        UIManager:show(Notification:new{ text = _("No download link in the feed") })
        return
    end
    local name = sanitise((item.author ~= "" and (item.author .. " - ") or "") .. item.title)
    local ext = item.url:match("/([a-z0-9]+)/?$") or "epub"
    if ext == "download" or #ext > 5 then ext = "epub" end
    local dest = BOOKS .. "/" .. name .. "." .. ext
    UIManager:show(Notification:new{ text = _("Downloading ") .. shortTitle(item.title) })
    if self:downloadFile(item.url, dest, false) then
        log("saved " .. dest)
        -- KOReader caches directory listings, so a file written behind its back
        -- stays invisible until something rescans
        local ui = self.owner and self.owner.ui
        if ui and ui.file_chooser and ui.file_chooser.refreshPath then
            pcall(function() ui.file_chooser:refreshPath() end)
        end
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{
            text = _("Saved to Books\n") .. name,
            ok_text = _("Open"),
            cancel_text = _("Close"),
            ok_callback = function()
                UIManager:close(self)
                if ui and ui.openFile then
                    pcall(function() ui:openFile(dest) end)
                end
            end,
        })
    else
        UIManager:show(Notification:new{ text = _("Download failed") })
    end
end

function Shelf:redraw()
    self[1] = nil
    self:render()
    UIManager:setDirty(self, "full")
end

function Shelf:shuffle()
    self:redraw()
end

function Shelf:refresh()
    self.online = NetworkMgr:isConnected()
    if not self.online then
        UIManager:show(Notification:new{ text = _("No Wi-Fi connection") })
        self:redraw()
        return
    end
    UIManager:show(Notification:new{ text = _("Refreshing") })
    self:fetchFeeds(function() self:redraw() end)
end

function Shelf:search()
    self:openSearchDialog()
end

function Shelf:onSwipe(arg, ges)
    if ges.direction == "south" then
        UIManager:close(self)
        return true
    end
end

return Shelf
