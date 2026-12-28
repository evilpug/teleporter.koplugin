--[[
Processes the bot's update queue. Runs in a subprocess: network and files only, no UI.

Delivery guarantee: the offset of a processed message is written to disk right after
the file is saved. If Wi-Fi drops or the device goes to sleep, the next check resumes
from the same place. Only this module owns the offset, the main process never touches it.
]]

local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local Api = require("teleporter_api")
local _ = require("teleporter_i18n")

local Sync = {}

local PART_PREFIX = ".teleporter-"
local FREE_SPACE_RESERVE = 10 * 1024 * 1024
local PENDING_TTL = 24 * 60 * 60 -- Telegram keeps undelivered updates for the same time
local HELP = _("Send a book as a file (document), up to 20 MB. 👍 on the message means it is already on the device.")

local function botId(token)
    return token:match("^(%d+):")
end

-- User ids exceed 2^31, so they are stored and compared as strings without an exponent
local function idToString(id)
    return string.format("%.0f", id)
end

local function senderName(from)
    local name = from.first_name or ""
    if from.last_name then name = name .. " " .. from.last_name end
    if from.username then name = name .. " (@" .. from.username .. ")" end
    return name
end

-- update_id is specific to each bot, so the bot id is stored next to it
local function readOffset(path, token)
    local file = io.open(path, "r")
    if not file then return 0 end
    local bot, offset = file:read("*a"):match("^(%d+) (%d+)")
    file:close()
    return bot == botId(token) and tonumber(offset) or 0
end

local function writeOffset(path, token, offset)
    local tmp = path .. ".new"
    local file = assert(io.open(tmp, "w"))
    file:write(string.format("%s %.0f\n", botId(token), offset))
    assert(file:close())
    assert(os.rename(tmp, path))
end

local function getUpdates(api, offset)
    return api:call("getUpdates", {
        offset = offset,
        limit = 100,
        timeout = 0,
        allowed_updates = { "message" },
    })
end

local function safeName(doc, file_path)
    local name = doc.file_name
    if not name or name == "" then
        local ext = file_path:match("%.(%w+)$")
        name = "telegram-" .. doc.file_unique_id .. (ext and "." .. ext or "")
    end
    name = name:gsub("%c", " "):gsub("^[%s.]+", "")
    name = util.getSafeFilename(name, nil, 200)
    return name ~= "" and name or "telegram-" .. doc.file_unique_id
end

-- Returns a free path and false, or the path of an already downloaded file and true.
local function pickPath(dir, name, size)
    local stem, ext = name:match("^(.+)(%.[^.]+)$")
    if not stem then stem, ext = name, "" end
    local path = dir .. "/" .. name
    local n = 1
    while true do
        local attr = lfs.attributes(path)
        if not attr then
            return path, false
        elseif size and attr.mode == "file" and attr.size == size then
            return path, true
        end
        n = n + 1
        path = string.format("%s/%s (%d)%s", dir, stem, n, ext)
    end
end

local function removeStaleParts(dir)
    for entry in lfs.dir(dir) do
        if entry:sub(1, #PART_PREFIX) == PART_PREFIX then
            os.remove(dir .. "/" .. entry)
        end
    end
end

--[[
Processes a single document. Returns:
  "saved" | "duplicate", path, name
  "rejected", text          - retrying is pointless, move on
  nil, text                 - temporary error, stop and retry later
]]
local function fetchDocument(api, dir, doc)
    if (doc.file_size or 0) > Api.MAX_FILE_SIZE then
        return "rejected", _("the file is larger than 20 MB, Telegram does not let bots download it")
    end

    local info, err, code = api:call("getFile", { file_id = doc.file_id })
    if not info then
        if code == 400 then
            return "rejected", err
        end
        return nil, err
    end

    local size = doc.file_size or info.file_size
    local name = safeName(doc, info.file_path)
    local path, exists = pickPath(dir, name, size)
    if exists then
        return "duplicate", path, name
    end

    local free = util.diskUsage(dir).available
    if free and size and free < size + FREE_SPACE_RESERVE then
        return nil, _("not enough space on the device")
    end

    local part = dir .. "/" .. PART_PREFIX .. doc.file_unique_id .. ".part"
    local ok
    ok, err, code = api:download(info.file_path, part)
    if ok then
        ok, err = os.rename(part, path)
    end
    if not ok then
        os.remove(part)
        if code == 400 or code == 403 or code == 404 then
            return "rejected", err
        end
        return nil, err
    end
    return "saved", path, name
end

--[[
opts: token, dir, offset_file, allowed = { ["id"] = name }
Returns { files = {{path, name, sender, time}}, rejected = {{name, reason}}, duplicates, strangers,
          new_senders = { ["id"] = {name, time} }, error }
]]
function Sync.run(opts)
    local api = Api.new(opts.token)
    local result = { files = {}, rejected = {}, duplicates = 0, strangers = 0, new_senders = {} }

    local made, mkdir_err = util.makePath(opts.dir)
    if not made then
        result.error = string.format(_("could not create the folder: %s"), tostring(mkdir_err))
        return result
    end
    removeStaleParts(opts.dir)

    local offset = readOffset(opts.offset_file, opts.token)

    -- Chat replies are optional: their failure must not get in the way of delivering books
    local function reply(message, text)
        api:call("sendMessage", {
            chat_id = message.chat.id,
            text = text,
            reply_parameters = { message_id = message.message_id },
        })
    end
    local function react(message)
        api:call("setMessageReaction", {
            chat_id = message.chat.id,
            message_id = message.message_id,
            reaction = { { type = "emoji", emoji = "👍" } },
        })
    end

    -- Returns nil, error if the queue has to stop at this message.
    -- On success the second value is the chat reply to send once the offset is written.
    local function process(message)
        if not message or message.chat.type ~= "private" or not message.from then
            return true
        end
        local sender_id = idToString(message.from.id)
        if not opts.allowed[sender_id] then
            result.strangers = result.strangers + 1
            -- The message will leave the queue, but findSenders still has to learn about the sender
            result.new_senders[sender_id] = { name = senderName(message.from), time = os.time() }
            return true
        end
        if not message.document then
            return true, function() reply(message, HELP) end
        end

        local status, detail, name = fetchDocument(api, opts.dir, message.document)
        if not status then
            return nil, detail
        elseif status == "rejected" then
            table.insert(result.rejected, {
                name = message.document.file_name or _("unnamed file"),
                reason = detail,
            })
            return true, function() reply(message, string.format(_("Failed: %s."), detail)) end
        elseif status == "duplicate" then
            result.duplicates = result.duplicates + 1
        else
            table.insert(result.files, {
                path = detail,
                name = name,
                sender = message.from.first_name,
                time = os.time(),
            })
        end
        return true, function() react(message) end
    end

    while true do
        local updates, err = getUpdates(api, offset)
        if not updates then
            result.error = err
            return result
        end
        -- The same request with a new offset confirms the previous batch to Telegram
        if #updates == 0 then
            return result
        end
        for _i, update in ipairs(updates) do
            local ok, answer = process(update.message)
            if not ok then
                result.error = answer
                return result
            end
            offset = update.update_id + 1
            writeOffset(opts.offset_file, opts.token, offset)
            if answer then answer() end
        end
    end
end

-- Senders from pending = { ["id"] = {name, time} } that are not due to be forgotten yet.
function Sync.freshPending(pending)
    local fresh = {}
    for id, sender in pairs(pending) do
        if os.time() - sender.time < PENDING_TTL then
            fresh[id] = sender
        end
    end
    return fresh
end

-- Who messaged the bot and isn't trusted yet: those noticed by earlier checks (opts.pending) and those
-- still in the queue. Doesn't advance the queue: a regular check will download the books in it.
function Sync.findSenders(opts)
    local api = Api.new(opts.token)
    local updates, err = getUpdates(api, readOffset(opts.offset_file, opts.token))
    if not updates then
        return { error = err }
    end
    local senders, seen = {}, {}
    local function add(id, name)
        if not seen[id] and not opts.allowed[id] then
            seen[id] = true
            table.insert(senders, { id = id, name = name })
        end
    end
    for id, sender in pairs(Sync.freshPending(opts.pending)) do
        add(id, sender.name)
    end
    for _i, update in ipairs(updates) do
        local message = update.message
        local from = message and message.chat.type == "private" and message.from
        if from then
            add(idToString(from.id), senderName(from))
        end
    end
    return { senders = senders }
end

function Sync.checkToken(opts)
    local me, err = Api.new(opts.token):call("getMe")
    if not me then
        return { error = err }
    end
    return { username = me.username }
end

return Sync
