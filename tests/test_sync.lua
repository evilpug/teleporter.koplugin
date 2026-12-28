-- Run from the plugin directory: lua tests/test_sync.lua
package.path = "./?.lua;" .. package.path

local queue
local broken_file -- file_id whose download fails

local Api = { MAX_FILE_SIZE = 20 * 1024 * 1024 }
Api.__index = Api
function Api.new() return setmetatable({}, Api) end
function Api:call(method, params)
    if method == "getFile" then
        return { file_path = "documents/" .. params.file_id }
    elseif method ~= "getUpdates" then
        return {}
    end
    local updates = {}
    for _, update in ipairs(queue) do
        if update.update_id >= params.offset and #updates < params.limit then
            table.insert(updates, update)
        end
    end
    return updates
end

function Api:download(file_path, target)
    if file_path == "documents/" .. tostring(broken_file) then
        return nil, "connection lost"
    end
    local file = assert(io.open(target, "wb"))
    file:write(file_path)
    file:close()
    return true
end

package.preload["teleporter_api"] = function() return Api end
package.preload["teleporter_i18n"] = function() return function(text) return text end end
package.preload["libs/libkoreader-lfs"] = function()
    return {
        dir = function() return function() end end,
        attributes = function(path)
            local file = io.open(path, "rb")
            if not file then return nil end
            local size = file:seek("end")
            file:close()
            return { mode = "file", size = size }
        end,
    }
end
package.preload["util"] = function()
    return {
        makePath = function() return true end,
        diskUsage = function() return {} end,
        getSafeFilename = function(name) return name end,
    }
end

local Sync = require("teleporter_sync")

local OWNER, GUEST = 1, 7000000002

local function message(update_id, user_id)
    return {
        update_id = update_id,
        message = {
            message_id = update_id,
            chat = { id = user_id, type = "private" },
            from = { id = user_id, first_name = "User", username = "u" .. user_id },
        },
    }
end

local function document(update_id, name, fields)
    local update = message(update_id, OWNER)
    update.message.document = {
        file_id = "file" .. update_id,
        file_unique_id = "unique" .. update_id,
        file_name = name,
    }
    for key, value in pairs(fields or {}) do
        update.message[key] = value
    end
    return update
end

local offset_file = os.tmpname()
local books_dir = os.tmpname()
os.remove(books_dir)
assert(os.execute("mkdir '" .. books_dir .. "'"))

local function options(pending, allowed)
    return {
        token = "123:abc",
        dir = books_dir,
        offset_file = offset_file,
        allowed = allowed or { ["1"] = "Owner" },
        pending = pending or {},
    }
end

local function test(name, func)
    os.remove(offset_file)
    queue = {}
    broken_file = nil
    func()
    print("ok - " .. name)
end

local function assertGuestFound(result)
    assert(#result.senders == 1, "senders found: " .. #result.senders)
    assert(result.senders[1].id == "7000000002")
    assert(result.senders[1].name == "User (@u7000000002)")
end

-- Checks both the report and the content on disk
local function assertSaved(result, expected)
    assert(#result.files == #expected, "files saved: " .. #result.files)
    for i, book in ipairs(expected) do
        assert(result.files[i].name == book.name, "saved: " .. result.files[i].name)
        -- The one who sent the message to the bot, not the author of a forwarded one
        assert(result.files[i].sender == "User")
        assert(result.files[i].time)
        local file = assert(io.open(books_dir .. "/" .. book.name, "rb"))
        assert(file:read("*a") == "documents/" .. book.id)
        file:close()
    end
end

test("sender is found in the queue", function()
    queue = { message(10, GUEST) }
    assertGuestFound(Sync.findSenders(options()))
end)

test("sender is found after an auto-check", function()
    queue = { message(10, GUEST) }
    local result = Sync.run(options())
    assert(result.strangers == 1)
    assertGuestFound(Sync.findSenders(options(result.new_senders)))
end)

test("sender behind a hundred other messages is found after a check", function()
    for i = 1, 100 do queue[i] = message(i, OWNER) end
    queue[101] = message(101, GUEST)
    assertGuestFound(Sync.findSenders(options(Sync.run(options()).new_senders)))
end)

test("sender both queued and remembered is offered once", function()
    queue = { message(10, GUEST) }
    local pending = Sync.run(options()).new_senders
    table.insert(queue, message(11, GUEST))
    assertGuestFound(Sync.findSenders(options(pending)))
end)

test("trusted sender is not offered", function()
    local pending = { ["7000000002"] = { name = "User", time = os.time() } }
    local result = Sync.findSenders(options(pending, { ["7000000002"] = "User" }))
    assert(#result.senders == 0)
end)

test("remembered sender is forgotten after a day", function()
    local pending = { ["7000000002"] = { name = "User", time = os.time() - 24 * 60 * 60 } }
    assert(#Sync.findSenders(options(pending)).senders == 0)
end)

test("file sent directly is saved", function()
    queue = { document(1, "direct.epub") }
    local result = Sync.run(options())
    assert(not result.error)
    assertSaved(result, { { name = "direct.epub", id = "file1" } })
end)

test("files forwarded from anyone are saved", function()
    queue = {
        document(1, "user.epub", { forward_origin = { type = "user", sender_user = { id = GUEST } } }),
        document(2, "hidden.epub", { forward_origin = { type = "hidden_user", sender_user_name = "X" } }),
        document(3, "channel.epub", { forward_origin = { type = "channel", chat = { id = -100 } } }),
    }
    local result = Sync.run(options())
    assert(not result.error and result.strangers == 0)
    assertSaved(result, {
        { name = "user.epub", id = "file1" },
        { name = "hidden.epub", id = "file2" },
        { name = "channel.epub", id = "file3" },
    })
end)

test("group of files resumes after a failed download", function()
    for i = 1, 3 do
        queue[i] = document(i, "group" .. i .. ".epub", { media_group_id = "g" })
    end
    broken_file = "file2"
    local result = Sync.run(options())
    assert(result.error == "connection lost")
    assertSaved(result, { { name = "group1.epub", id = "file1" } })

    broken_file = nil
    result = Sync.run(options())
    assert(not result.error and result.duplicates == 0)
    assertSaved(result, {
        { name = "group2.epub", id = "file2" },
        { name = "group3.epub", id = "file3" },
    })
end)

os.remove(offset_file)
os.execute("rm -r '" .. books_dir .. "'")
