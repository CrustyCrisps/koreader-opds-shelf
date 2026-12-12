--[[
Get Books: one-action openers for the online calibre-web OPDS catalogue.
Registers with KOReader's Dispatcher (bindable to gestures) and with SimpleUI's
Quick Action registry (so they can sit on a home screen or a Custom Screen).
]]

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Notification = require("ui/widget/notification")
local _ = require("gettext")

local LOG = "/mnt/us/calibre-shelf.log"

local function log(msg)
    local fh = io.open(LOG, "a")
    if fh then
        fh:write(os.date("%Y-%m-%d %H:%M:%S ") .. tostring(msg) .. "\n")
        fh:close()
    end
end

-- id, label, dispatcher event, OPDS path under the catalogue root, and a
-- BasicUI icon path. A path containing %s opens the search prompt instead of
-- a fixed feed.
local ICON = "/mnt/us/koreader/plugins/simpleui.koplugin/icons/"
local ACTIONS = {
    { id = "calibre_online_search",  label = _("Search calibre"),  event = "CalibreOnlineSearch",  path = "search/%s", icon = ICON .. "library.svg" },
    { id = "calibre_online_new",     label = _("Newest books"),    event = "CalibreOnlineNew",     path = "new",       icon = ICON .. "recent.svg" },
    { id = "calibre_online_unread",  label = _("Unread books"),    event = "CalibreOnlineUnread",  path = "unreadbooks", icon = ICON .. "continue.svg" },
    { id = "calibre_online_rated",   label = _("Top rated books"), event = "CalibreOnlineRated",   path = "rated",     icon = ICON .. "stats.svg" },
    { id = "calibre_online_shelves", label = _("Shelves"),         event = "CalibreOnlineShelves", path = "shelfindex", icon = ICON .. "collections.svg" },
    { id = "calibre_online_shelf",   label = _("Get books"),       event = "CalibreOnlineShelf",   path = "@shelf",    icon = ICON .. "custom.svg" },
}

local CalibreSearch = WidgetContainer:extend{
    name = "calibreshelf",
    is_doc_only = false,
}

function CalibreSearch:init()
    local Dispatcher = require("dispatcher")
    for _, action in ipairs(ACTIONS) do
        pcall(function()
            Dispatcher:registerAction(action.id, {
                category = "none",
                event = action.event,
                title = action.label,
                filemanager = true,
            })
        end)
    end
    self:registerSimpleUIActions()

end

function CalibreSearch:registerSimpleUIActions()
    local QA = nil
    pcall(function() QA = require("features/sui_quickactions") end)
    if not QA or not QA.register then
        log("SimpleUI QA not available")
        return
    end
    local count = 0
    for _, action in ipairs(ACTIONS) do
        local path = action.path
        local ok = pcall(function()
            QA.register({
                id = action.id,
                label = action.label,
                icon = action.icon,
                kind = "dialog",
                execute = function(ctx) self:run(path) end,
            })
        end)
        if ok then count = count + 1 end
    end
    log("registered " .. count .. " actions with SimpleUI QA")
end

-- Dispatcher entry points -------------------------------------------------
function CalibreSearch:onCalibreOnlineSearch()  self:open("search/%s") return true end
function CalibreSearch:onCalibreOnlineNew()     self:open("new") return true end
function CalibreSearch:onCalibreOnlineUnread()  self:open("unreadbooks") return true end
function CalibreSearch:onCalibreOnlineRated()   self:open("rated") return true end
function CalibreSearch:onCalibreOnlineShelves() self:open("shelfindex") return true end
function CalibreSearch:onCalibreOnlineShelf()   self:openShelf() return true end

-- Opens the cover-grid screen.
function CalibreSearch:openShelf()
    local ok, err = pcall(function()
        local Shelf = require("shelf")
        local screen = Shelf:new{ owner = self }
        UIManager:show(screen)
    end)
    if not ok then
        log("shelf ERROR: " .. tostring(err))
        UIManager:show(Notification:new{ text = _("Could not open Get books, see calibre-shelf.log") })
    end
end

-- Fetches an OPDS feed and returns its entries, using a headless browser so
-- its parser and credentials handling are reused as-is.
function CalibreSearch:fetchItems(shelf, url)
    local ok, items = pcall(function()
        package.path = package.path .. ";" .. DataStorage:getDataDir()
            .. "/plugins/opds.koplugin/?.lua"
        local OPDSBrowser = require("opdsbrowser")
        local sfile = LuaSettings:open(DataStorage:getSettingsDir() .. "/opds.lua")
        local browser = OPDSBrowser:new{
            settings = sfile:readSetting("settings", {}),
            servers = sfile:readSetting("servers", {}),
            downloads = {},
            pending_syncs = {},
            title = _("Get books"),
            is_popout = false,
            is_borderless = true,
            title_bar_fm_style = true,
            _manager = {
                updated = false,
                downloads = {},
                ui = self.ui,
                showFileDownloadedDialog = function() end,
                confirmDownloadDownloadList = function() end,
                confirmClearDownloadList = function() end,
            },
        }
        browser.root_catalog_username = shelf.user
        browser.root_catalog_password = shelf.pass
        return browser:genItemTableFromURL(url)
    end)
    if not ok then
        log("fetch ERROR: " .. tostring(items))
        return {}
    end
    return items or {}
end

function CalibreSearch:run(path)
    if path == "@shelf" then
        self:openShelf()
    else
        self:open(path)
    end
end

function CalibreSearch:findOnlineServer()
    local sfile = LuaSettings:open(DataStorage:getSettingsDir() .. "/opds.lua")
    local servers = sfile:readSetting("servers", {}) or {}
    for _, server in ipairs(servers) do
        local title = (server.title or ""):lower()
        if (server.url or ""):match("^https") and title:find("calibre") then
            return server, sfile
        end
    end
    return nil, sfile
end

function CalibreSearch:open(path)
    local ok, err = pcall(function()
        package.path = package.path .. ";" .. DataStorage:getDataDir()
            .. "/plugins/opds.koplugin/?.lua"
        local OPDSBrowser = require("opdsbrowser")

        local server, sfile = self:findOnlineServer()
        if not server then
            UIManager:show(Notification:new{ text = _("No online calibre catalogue configured") })
            log("no online server found")
            return
        end

        local target = path
        if not target:find("://") then
            local url = server.url
            if not url:match("/$") then url = url .. "/" end
            target = url .. path
        end
        log("opening " .. target)

        local manager = {
            updated = false,
            downloads = {},
            ui = self.ui,
            showFileDownloadedDialog = function(_, file)
                UIManager:show(Notification:new{ text = _("Saved: ") .. tostring(file) })
            end,
            confirmDownloadDownloadList = function() end,
            confirmClearDownloadList = function() end,
        }

        self.browser = OPDSBrowser:new{
            settings = sfile:readSetting("settings", {}),
            servers = sfile:readSetting("servers", {}),
            downloads = sfile:readSetting("downloads", {}),
            pending_syncs = sfile:readSetting("pending_syncs", {}),
            title = _("Get books"),
            is_popout = false,
            is_borderless = true,
            title_bar_fm_style = true,
            _manager = manager,
            close_callback = function()
                if self.browser then
                    UIManager:close(self.browser)
                    self.browser = nil
                end
            end,
        }
        self.browser.root_catalog_username = server.username
        self.browser.root_catalog_password = server.password
        UIManager:show(self.browser)

        if path:find("%%s") then
            self.browser.catalog_title = _("Search results")
            self.browser:searchCatalog(target)
        else
            self.browser.catalog_title = _("Get books")
            self.browser:updateCatalog(target)
        end
    end)
    if not ok then
        log("ERROR: " .. tostring(err))
        UIManager:show(Notification:new{ text = _("Could not open the catalogue, see calibre-shelf.log") })
    end
end

return CalibreSearch
