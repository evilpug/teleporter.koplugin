-- Run from the plugin directory: lua tests/test_main.lua
package.path = "./?.lua;" .. package.path

local data = {} -- plugin settings
local shown, opened, events
local missing = {} -- paths that no longer exist

local function stub(name, value)
    package.preload[name] = function() return value end
end

local function widget(kind)
    return { new = function(_, fields) fields.kind = kind return fields end }
end

stub("ui/widget/confirmbox", widget("confirm"))
stub("ui/widget/infomessage", widget("info"))
stub("ui/widget/inputdialog", widget("input"))
stub("ui/widget/notification", widget("notification"))
stub("ui/widget/container/widgetcontainer", {
    extend = function(_, class) class.__index = class return class end,
})
stub("ui/uimanager", {
    show = function(_, shown_widget) shown = shown_widget end,
    scheduleIn = function() end,
    unschedule = function() end,
})
stub("luasettings", {
    open = function()
        return {
            readSetting = function(_, key, default)
                if data[key] == nil then data[key] = default end
                return data[key]
            end,
            saveSetting = function(_, key, value) data[key] = value end,
            has = function(_, key) return data[key] ~= nil end,
            flush = function() end,
        }
    end,
})
stub("libs/libkoreader-lfs", {
    attributes = function(path) return not missing[path] and "file" or nil end,
})
stub("apps/filemanager/filemanagerutil", {
    openFile = function(_, path)
        opened = path
        table.insert(events, "open")
    end,
})
stub("apps/filemanager/filemanager", {})
stub("apps/reader/readerui", {})
stub("datastorage", { getSettingsDir = function() return "." end })
stub("device", { isKindle = function() return true end })
stub("dispatcher", { registerAction = function() end })
stub("ui/network/manager", {})
stub("string.buffer", {})
stub("ffi/util", {})
stub("logger", { warn = function() end })
stub("teleporter_sync", {})
stub("teleporter_i18n", function(text) return text end)

local TelePorter = require("main")
TelePorter.path = "./no-such-folder"
TelePorter.ui = { menu = { registerToMainMenu = function() end } }
TelePorter:init()

local function book(name)
    return { path = "/books/" .. name, name = name, sender = "Ann", time = 0 }
end

local function recentItem()
    local items = {}
    TelePorter:addToMainMenu(items)
    for _, item in ipairs(items.teleporter.sub_item_table) do
        if item.text == "Recent books" then return item end
    end
end

local menu = { closeMenu = function() table.insert(events, "close menu") end }

local function test(name, func)
    data.recent = nil
    shown, opened, events, missing = nil, nil, {}, {}
    func()
    print("ok - " .. name)
end

test("notification names the sender", function()
    TelePorter:handleSyncResult({ files = { book("a.epub") } }, false)
    assert(shown.kind == "notification" and shown.text == "Ann: a.epub", shown.text)
    TelePorter:handleSyncResult({ files = { book("b.epub"), book("c.epub") } }, false)
    assert(shown.text == "Ann: b.epub and 1 more", shown.text)
end)

test("recent books are disabled until something is downloaded", function()
    assert(not recentItem().enabled_func())
    TelePorter:handleSyncResult({ files = {} }, false)
    assert(not recentItem().enabled_func())
    TelePorter:handleSyncResult({ files = { book("a.epub") } }, false)
    assert(recentItem().enabled_func())
end)

test("only the 20 newest books are kept, newest first", function()
    for i = 1, 25 do
        TelePorter:handleSyncResult({ files = { book(i .. ".epub") } }, false)
    end
    local items = recentItem().sub_item_table_func()
    assert(#items == 20)
    assert(items[1].text == "Ann: 25.epub" and items[20].text == "Ann: 6.epub")
end)

test("a book downloaded again is listed once", function()
    TelePorter:handleSyncResult({ files = { book("a.epub"), book("b.epub") } }, false)
    TelePorter:handleSyncResult({ files = { book("a.epub") } }, false)
    local items = recentItem().sub_item_table_func()
    assert(#items == 2 and items[1].text == "Ann: a.epub")
end)

test("a book opens after the menu is closed", function()
    TelePorter:handleSyncResult({ files = { book("a.epub") } }, false)
    recentItem().sub_item_table_func()[1].callback(menu)
    assert(opened == "/books/a.epub")
    assert(table.concat(events, ", ") == "close menu, open")
end)

test("a missing book shows a message instead of opening", function()
    TelePorter:handleSyncResult({ files = { book("a.epub") } }, false)
    missing["/books/a.epub"] = true
    recentItem().sub_item_table_func()[1].callback(menu)
    assert(#events == 0 and shown.kind == "info")
end)

test("the Open button after a manual check opens the book", function()
    TelePorter:handleSyncResult({ files = { book("a.epub") } }, true)
    assert(shown.kind == "confirm")
    shown.ok_callback()
    assert(opened == "/books/a.epub")
end)
