--[[
TelePorter: books from Telegram for KOReader.

main.lua            - menu, schedule, background jobs
teleporter_sync.lua - processes the bot's update queue (in a subprocess)
teleporter_api.lua  - HTTPS client for the Bot API
teleporter_i18n.lua - translation lookup, Russian texts are in teleporter_ru.lua
]]

local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local buffer = require("string.buffer")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local Sync = require("teleporter_sync")
local _ = require("teleporter_i18n")

local TITLE = "TelePorter"
local SETTINGS_FILE = DataStorage:getSettingsDir() .. "/teleporter.lua"
local OFFSET_FILE = DataStorage:getSettingsDir() .. "/teleporter.offset"

local JOB_TIMEOUT = 20 * 60 -- a stuck background job gets killed
local MIN_AUTO_GAP = 60 -- at most once a minute, even if Wi-Fi is flapping
local RESUME_DELAY = 15 -- Wi-Fi takes a while to come up after resume
local RESUME_TRIES = 6
local RECENT_LIMIT = 20

-- KOReader recreates the plugin on every switch between the file manager and a book.
-- This state must survive those switches, so it lives at module level.
local settings
local job -- { pid, fd, started, callback, wait_message }
local tick_scheduled = false
local resume_tries_left = 0
local last_auto_check = 0

local TelePorter = WidgetContainer:extend{
    name = "teleporter",
    is_doc_only = false,
}

-- Settings --------------------------------------------------------------------

local function save(key, value)
    settings:saveSetting(key, value)
    settings:flush()
end

local function isTokenValid(token)
    return token:match("^%d+:[%w_%-]+$") ~= nil and #token > 30
end

local function getDir()
    local dir = settings:readSetting("dir")
    if dir then return dir end
    if Device:isKindle() then
        -- The native Kindle library also picks up PDF, MOBI and AZW3 from here
        return "/mnt/us/documents/Telegram"
    end
    local home = G_reader_settings:readSetting("home_dir") or Device.home_dir or "."
    return home .. "/Telegram"
end

local function getInterval()
    return settings:readSetting("interval", 15) -- minutes, 0 = off
end

local function jobOptions(token)
    return {
        token = token or settings:readSetting("token"),
        dir = getDir(),
        offset_file = OFFSET_FILE,
        allowed = settings:readSetting("allowed", {}),
        pending = settings:readSetting("pending", {}),
    }
end

-- Unknown senders noticed by a check: "Add sender" will offer them
local function rememberSenders(new_senders)
    local pending = Sync.freshPending(settings:readSetting("pending", {}))
    for id, sender in pairs(new_senders) do
        pending[id] = sender
    end
    save("pending", pending)
end

local function forgetSender(id)
    local pending = settings:readSetting("pending", {})
    pending[id] = nil
    save("pending", pending)
end

local function isConfigured()
    return settings:has("token") and next(settings:readSetting("allowed", {})) ~= nil
end

-- Newest first. A file sent again after it was deleted gets the same path, so it replaces the old entry.
local function rememberBooks(files)
    local recent = settings:readSetting("recent", {})
    for _i, file in ipairs(files) do
        for i = #recent, 1, -1 do
            if recent[i].path == file.path then table.remove(recent, i) end
        end
        table.insert(recent, 1, file)
    end
    while #recent > RECENT_LIMIT do table.remove(recent) end
    save("recent", recent)
end

-- Background jobs -------------------------------------------------------------

local pollJob

local function reap(pid)
    if not ffiutil.isSubProcessDone(pid) then
        UIManager:scheduleIn(1, reap, pid)
    end
end

local function finishJob(result)
    local finished = job
    job = nil
    UIManager:allowStandby()
    finished.callback(result)
end

pollJob = function()
    if not job then return end
    -- Order matters: check "has it finished" first, then "is there any data"
    local done = ffiutil.isSubProcessDone(job.pid)
    if done or ffiutil.getNonBlockingReadSize(job.fd) ~= 0 then
        local ok, result = pcall(buffer.decode, ffiutil.readAllFromFD(job.fd))
        if not done then reap(job.pid) end
        if not ok or type(result) ~= "table" then
            result = { error = _("the background job crashed") }
        end
        finishJob(result)
    elseif os.time() - job.started > JOB_TIMEOUT then
        ffiutil.terminateSubProcess(job.pid)
        ffiutil.readAllFromFD(job.fd)
        reap(job.pid)
        finishJob({ error = _("the check took too long and was stopped") })
    else
        UIManager:scheduleIn(0.5, pollJob)
    end
end

-- Networking in KOReader blocks the UI, so the work is done in a subprocess.
local function startJob(task, options, callback)
    if job then return false end
    local pid, fd = ffiutil.runInSubProcess(function(_pid, write_fd)
        local ok, result = pcall(task, options)
        if not ok then
            logger.warn("TelePorter:", result)
            result = { error = string.format(_("internal error: %s"), tostring(result)) }
        end
        ffiutil.writeToFD(write_fd, buffer.encode(result), true)
    end, true)
    if not pid then
        UIManager:nextTick(callback, { error = _("could not start the background job") })
        return true
    end
    job = { pid = pid, fd = fd, started = os.time(), callback = callback }
    UIManager:preventStandby()
    UIManager:scheduleIn(0.2, pollJob)
    return true
end

local function killJob()
    if job then
        ffiutil.terminateSubProcess(job.pid)
        ffiutil.readAllFromFD(job.fd) -- closes our end of the pipe
        reap(job.pid)
        UIManager:unschedule(pollJob)
        UIManager:allowStandby()
        if job.wait_message then
            -- Otherwise KOReader won't exit: it waits for all windows to close
            UIManager:close(job.wait_message)
        end
        job = nil
    end
end

-- User-initiated job: shows a wait message. Tapping it hides the message, the job goes on.
local function runInteractive(text, task, options, callback)
    if NetworkMgr:willRerunWhenConnected(function()
        runInteractive(text, task, options, callback)
    end) then
        return
    end
    local wait_message = InfoMessage:new{ text = text }
    local started = startJob(task, options, function(result)
        UIManager:close(wait_message)
        callback(result)
    end)
    if started then
        if job then job.wait_message = wait_message end
        UIManager:show(wait_message)
    else
        UIManager:show(InfoMessage:new{
            text = _("A check is already running. Try again in a minute."),
            timeout = 4,
        })
    end
end

-- Queue check -----------------------------------------------------------------

local function describeResult(result)
    local lines = {}
    if #result.files > 0 then
        table.insert(lines, string.format(_("Files downloaded: %d"), #result.files))
        for i, file in ipairs(result.files) do
            if i > 10 then
                table.insert(lines, "…")
                break
            end
            table.insert(lines, "• " .. file.name)
        end
    end
    for _i, item in ipairs(result.rejected) do
        table.insert(lines, string.format(_("Not downloaded: “%s”, %s."), item.name, item.reason))
    end
    if result.duplicates > 0 then
        table.insert(lines, string.format(_("Already on the device: %d"), result.duplicates))
    end
    if result.strangers > 0 then
        table.insert(lines, string.format(_("Skipped messages from unknown senders: %d"), result.strangers))
    end
    if result.error then
        table.insert(lines, string.format(_("Error: %s."), result.error))
    elseif #lines == 0 then
        table.insert(lines, _("No new files."))
    end
    return table.concat(lines, "\n")
end

-- menu is the open menu to close first, if any
local function openBook(path, menu)
    -- KOReader would close the current book before noticing that the file is gone
    if lfs.attributes(path, "mode") ~= "file" then
        UIManager:show(InfoMessage:new{ text = _("The file has been moved or deleted.") })
        return
    end
    if menu then menu:closeMenu() end
    -- The user may have switched between the file manager and a book meanwhile
    local FileManager = require("apps/filemanager/filemanager")
    local ReaderUI = require("apps/reader/readerui")
    local ui = ReaderUI.instance or FileManager.instance
    require("apps/filemanager/filemanagerutil").openFile(ui, path, nil, true)
end

function TelePorter:handleSyncResult(result, interactive)
    result.files = result.files or {}
    result.rejected = result.rejected or {}
    result.duplicates = result.duplicates or 0
    result.strangers = result.strangers or 0

    if result.new_senders then
        rememberSenders(result.new_senders)
    end

    local text = describeResult(result)
    save("last_check", { time = os.time(), text = text })
    if result.error then
        logger.warn("TelePorter:", result.error)
    end

    if #result.files > 0 then
        rememberBooks(result.files)
        local FileManager = require("apps/filemanager/filemanager")
        if FileManager.instance then
            FileManager.instance:onRefresh()
        end
    end

    if not interactive then
        -- Don't interrupt reading: just a notification, and only if there is something new
        if #result.files > 0 then
            local first = result.files[1]
            local suffix = #result.files > 1 and string.format(_(" and %d more"), #result.files - 1) or ""
            UIManager:show(Notification:new{
                text = string.format("%s: %s%s", first.sender, first.name, suffix),
                timeout = 5,
            })
        end
    elseif #result.files == 1 and not result.error then
        UIManager:show(ConfirmBox:new{
            text = text,
            ok_text = _("Open"),
            cancel_text = _("Close"),
            ok_callback = function() openBook(result.files[1].path) end,
        })
    else
        UIManager:show(InfoMessage:new{ text = text })
    end
end

function TelePorter:checkNow()
    if not settings:has("token") then
        self:askToken()
    elseif not settings:has("bot_name") then
        self:applyToken(settings:readSetting("token")) -- the token from the file hasn't been verified yet
    elseif not isConfigured() then
        self:addSender()
    else
        runInteractive(_("Checking Telegram…"), Sync.run, jobOptions(), function(result)
            self:handleSyncResult(result, true)
        end)
    end
end

-- Schedule --------------------------------------------------------------------

local scheduleTick

local function tick()
    tick_scheduled = false
    if not isConfigured() or getInterval() == 0 then return end
    if not NetworkMgr:isConnected() then
        -- Never turn Wi-Fi on ourselves: wait for the event or the next tick
        if resume_tries_left > 0 then
            resume_tries_left = resume_tries_left - 1
            return scheduleTick(RESUME_DELAY)
        end
    else
        local wait = last_auto_check + MIN_AUTO_GAP - os.time()
        if wait > 0 then
            return scheduleTick(wait)
        end
        last_auto_check = os.time()
        startJob(Sync.run, jobOptions(), function(result)
            TelePorter:handleSyncResult(result, false)
        end)
    end
    resume_tries_left = 0
    scheduleTick(getInterval() * 60)
end

scheduleTick = function(delay)
    UIManager:unschedule(tick)
    tick_scheduled = false
    if isConfigured() and getInterval() > 0 then
        UIManager:scheduleIn(delay, tick)
        tick_scheduled = true
    end
end

function TelePorter:onResume()
    resume_tries_left = RESUME_TRIES
    scheduleTick(RESUME_DELAY)
end

function TelePorter:onSuspend()
    UIManager:unschedule(tick)
    tick_scheduled = false
end

function TelePorter:onNetworkConnected()
    scheduleTick(3)
end

function TelePorter:onExit()
    killJob()
end

TelePorter.onRestart = TelePorter.onExit

function TelePorter:stopPlugin()
    UIManager:unschedule(tick)
    tick_scheduled = false
    killJob()
end

-- Connecting the bot and senders ----------------------------------------------

function TelePorter:applyToken(token)
    runInteractive(_("Checking the token…"), Sync.checkToken, jobOptions(token), function(result)
        if result.error then
            UIManager:show(InfoMessage:new{ text = string.format(_("Bot not connected: %s."), result.error) })
            return
        end
        save("token", token)
        save("bot_name", result.username)
        if isConfigured() then
            scheduleTick(3)
            UIManager:show(InfoMessage:new{ text = string.format(_("Connected to bot @%s"), result.username) })
        else
            self:addSender()
        end
    end)
end

function TelePorter:askToken()
    local dialog
    dialog = InputDialog:new{
        title = _("Bot token"),
        description = _("Get a token from @BotFather. To avoid typing it here, put a token.txt file in the plugin folder and restart KOReader."),
        input = "",
        input_hint = "123456789:AA…",
        buttons = { {
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Connect"),
                is_enter_default = true,
                callback = function()
                    local token = dialog:getInputText():gsub("%s", "")
                    if not isTokenValid(token) then
                        UIManager:show(InfoMessage:new{ text = _("This does not look like a bot token."), timeout = 4 })
                        return
                    end
                    UIManager:close(dialog)
                    self:applyToken(token)
                end,
            },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function TelePorter:addSender()
    UIManager:show(ConfirmBox:new{
        text = string.format(
            _("Send any message to @%s from the Telegram account you want to receive books from. Then tap “Done”."),
            settings:readSetting("bot_name") or "?"),
        ok_text = _("Done"),
        cancel_text = _("Cancel"),
        ok_callback = function()
            runInteractive(_("Looking for the sender…"), Sync.findSenders, jobOptions(), function(result)
                if result.error then
                    UIManager:show(InfoMessage:new{ text = string.format(_("Error: %s."), result.error) })
                elseif #result.senders == 0 then
                    UIManager:show(InfoMessage:new{ text = _("No new senders. Message the bot and try again.") })
                else
                    self:confirmSender(result.senders, 1)
                end
            end)
        end,
    })
end

-- Anyone can message the bot, so the device owner confirms every sender.
function TelePorter:confirmSender(senders, index)
    local sender = senders[index]
    if not sender then
        if isConfigured() then self:checkNow() end
        return
    end
    UIManager:show(ConfirmBox:new{
        text = string.format(_("Accept files from this person?\n\n%s\nid %s"), sender.name, sender.id),
        ok_text = _("Accept"),
        cancel_text = _("No"),
        ok_callback = function()
            local allowed = settings:readSetting("allowed", {})
            allowed[sender.id] = sender.name
            save("allowed", allowed)
            forgetSender(sender.id)
            self:confirmSender(senders, index + 1)
        end,
        cancel_callback = function()
            forgetSender(sender.id)
            self:confirmSender(senders, index + 1)
        end,
    })
end

-- Menu ------------------------------------------------------------------------

-- minutes, name after "Auto-check:", name as a menu item
local INTERVALS = {
    { 0, _("off"), _("Off") },
    { 5, _("every 5 minutes"), _("Every 5 minutes") },
    { 15, _("every 15 minutes"), _("Every 15 minutes") },
    { 30, _("every 30 minutes"), _("Every 30 minutes") },
    { 60, _("every hour"), _("Every hour") },
}

local function intervalName(value)
    for _i, item in ipairs(INTERVALS) do
        if item[1] == value then return item[2] end
    end
    return string.format(_("every %d min"), value)
end

local function intervalMenu()
    local items = {}
    for _i, item in ipairs(INTERVALS) do
        local minutes = item[1]
        table.insert(items, {
            text = item[3],
            radio = true,
            checked_func = function() return getInterval() == minutes end,
            callback = function()
                save("interval", minutes)
                scheduleTick(minutes * 60)
            end,
        })
    end
    return items
end

local function recentMenu()
    local items = {}
    for _i, book in ipairs(settings:readSetting("recent", {})) do
        table.insert(items, {
            text = string.format("%s: %s", book.sender, book.name),
            -- Shown on long press
            help_text = string.format("%s\n\n%s, %s", book.name, book.sender, os.date("%Y-%m-%d %H:%M", book.time)),
            -- The menu runs the callback before closing itself, too late for opening a book
            keep_menu_open = true,
            callback = function(menu) openBook(book.path, menu) end,
        })
    end
    return items
end

function TelePorter:sendersMenu()
    local items = {}
    for id, name in pairs(settings:readSetting("allowed", {})) do
        table.insert(items, {
            text = name,
            keep_menu_open = true,
            callback = function(menu)
                UIManager:show(ConfirmBox:new{
                    text = string.format(_("Stop accepting files from this person?\n\n%s"), name),
                    ok_text = _("Remove"),
                    cancel_text = _("Cancel"),
                    ok_callback = function()
                        local allowed = settings:readSetting("allowed", {})
                        allowed[id] = nil
                        save("allowed", allowed)
                        menu.item_table = self:sendersMenu()
                        menu:updateItems()
                    end,
                })
            end,
        })
    end
    table.sort(items, function(a, b) return a.text < b.text end)
    if #items > 0 then
        items[#items].separator = true
    end
    table.insert(items, {
        text = _("Add sender"),
        enabled_func = function() return settings:has("token") end,
        callback = function() self:addSender() end,
    })
    return items
end

function TelePorter:addToMainMenu(menu_items)
    menu_items.teleporter = {
        text = TITLE,
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Check now"),
                callback = function() self:checkNow() end,
            },
            {
                text_func = function()
                    local last = settings:readSetting("last_check")
                    return string.format(_("Last check: %s"), last and os.date("%Y-%m-%d %H:%M", last.time) or _("none yet"))
                end,
                enabled_func = function() return settings:has("last_check") end,
                keep_menu_open = true,
                callback = function()
                    UIManager:show(InfoMessage:new{ text = settings:readSetting("last_check").text })
                end,
            },
            {
                text = _("Recent books"),
                enabled_func = function() return #settings:readSetting("recent", {}) > 0 end,
                sub_item_table_func = recentMenu,
                separator = true,
            },
            {
                text_func = function() return string.format(_("Auto-check: %s"), intervalName(getInterval())) end,
                sub_item_table = intervalMenu(),
            },
            {
                text_func = function() return string.format(_("Folder: %s"), getDir()) end,
                keep_menu_open = true,
                callback = function(menu)
                    require("ui/downloadmgr"):new{
                        onConfirm = function(path)
                            save("dir", path)
                            menu:updateItems()
                        end,
                    }:chooseDir()
                end,
            },
            {
                text_func = function()
                    local name = settings:readSetting("bot_name")
                    return string.format(_("Bot: %s"), name and "@" .. name or _("not connected"))
                end,
                callback = function() self:askToken() end,
            },
            {
                text = _("Trusted senders"),
                sub_item_table_func = function() return self:sendersMenu() end,
            },
        },
    }
end

function TelePorter:onDispatcherRegisterActions()
    Dispatcher:registerAction("teleporter_check", {
        category = "none",
        event = "TelePorterCheck",
        title = _("TelePorter: check"),
        general = true,
    })
end

function TelePorter:onTelePorterCheck()
    self:checkNow()
    return true
end

-- Startup ---------------------------------------------------------------------

-- token.txt saves the user from typing the token on the on-screen keyboard.
-- The file is deleted after reading: the token is kept only in the settings.
function TelePorter:importTokenFile()
    local path = self.path .. "/token.txt"
    local file = io.open(path, "r")
    if not file then return end
    local token = file:read("*a"):gsub("^\239\187\191", ""):gsub("%s", "")
    file:close()
    os.remove(path)
    if isTokenValid(token) then
        -- Save right away: if there is no Wi-Fi now, "Check now" will pick up from here
        save("token", token)
        settings:delSetting("bot_name")
        settings:flush()
        UIManager:scheduleIn(2, function() self:applyToken(token) end)
    else
        UIManager:show(InfoMessage:new{ text = _("The text in token.txt does not look like a token. Check the file and put it there again.") })
    end
end

function TelePorter:init()
    settings = settings or LuaSettings:open(SETTINGS_FILE)
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    self:importTokenFile()
    if not tick_scheduled then
        scheduleTick(5)
    end
end

return TelePorter
