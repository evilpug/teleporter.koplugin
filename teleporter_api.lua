--[[
Minimal Telegram Bot API client.

All calls are blocking, so they only run in a subprocess (see main.lua).

The token is part of the URL, and KOReader's stock https doesn't verify the server certificate.
Hence the custom connection here, which verifies both the chain and the host name.
The URL never ends up in the log or in an error message.
]]

local http = require("socket.http")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local socket = require("socket")
local socketutil = require("socketutil")
local ssl = require("ssl")
local _ = require("teleporter_i18n")

local Api = {
    ROOT = "https://api.telegram.org",
    CA_FILE = "data/ca-bundle.crt", -- shipped with KOReader, path is relative to its directory
    MAX_FILE_SIZE = 20 * 1024 * 1024, -- getFile limit of the Bot API
    BLOCK_TIMEOUT = 20, -- seconds without a single byte
    DOWNLOAD_TIMEOUT = 600, -- seconds per file
}
Api.__index = Api

function Api.new(token)
    return setmetatable({ token = token }, Api)
end

local SAN_OID = "2.5.29.17" -- subjectAltName

local function hostMatches(host, pattern)
    host, pattern = host:lower(), pattern:lower()
    if host == pattern then return true end
    -- "*.example.org" covers exactly one level
    local suffix = pattern:match("^%*(%..+)$")
    return suffix ~= nil and host:match("^[^.]+(%..+)$") == suffix
end

local function certificateIsFor(cert, host)
    local san = cert and cert:extensions()[SAN_OID]
    for _i, name in ipairs(san and san.dNSName or {}) do
        if hostMatches(host, name) then return true end
    end
    return false
end

-- Connection factory for LuaSocket: http.request{ create = secureSocket }
local function secureSocket()
    local try = socket.try
    local conn = { sock = try(socket.tcp()) }

    function conn:settimeout()
        return self.sock:settimeout(Api.BLOCK_TIMEOUT)
    end

    function conn:connect(host, port)
        try(self.sock:connect(host, port))
        self.sock = try(ssl.wrap(self.sock, {
            mode = "client",
            protocol = "any",
            options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
            verify = "peer",
            cafile = Api.CA_FILE,
        }))
        self.sock:sni(host)
        self.sock:settimeout(Api.BLOCK_TIMEOUT)
        try(self.sock:dohandshake())
        if not certificateIsFor(self.sock:getpeercertificate(), host) then
            self.sock:close()
            try(nil, "certificate host mismatch")
        end
        return 1
    end

    -- Delegate the other methods (send, receive, close...) to the current socket
    return setmetatable(conn, {
        __index = function(_conn, method)
            return function(self, ...)
                return self.sock[method](self.sock, ...)
            end
        end,
    })
end

local function describeNetworkError(err)
    err = tostring(err)
    if err:find("certificate") then
        return _("could not verify the server certificate. Check the date and time on the device")
    elseif err == "timeout" or err == "wantread" or err == "wantwrite" or err == "sink timeout" then
        return _("the Telegram server did not respond in time")
    elseif err:find("host") or err:find("resolution") or err:find("unreachable") then
        return _("no internet access")
    elseif err == "closed" then
        return _("the connection was lost")
    end
    return string.format(_("network error (%s)"), err)
end

local function describeApiError(code, description)
    if code == 401 or code == 404 then
        return _("Telegram rejected the bot token")
    elseif code == 409 then
        return _("another program is already polling this bot, or it has a webhook enabled. Create a separate bot for this device")
    elseif code == 429 then
        return _("Telegram asks to wait, too many requests")
    end
    return string.format(_("Telegram returned error %s: %s"), tostring(code), tostring(description))
end

-- Returns result, or nil, error text, response code (nil if there was no response).
function Api:call(method, params)
    local body = rapidjson.encode(params or {})
    local chunks = {}
    socketutil:set_timeout(self.BLOCK_TIMEOUT, 60)
    local ok, status = http.request{
        url = string.format("%s/bot%s/%s", self.ROOT, self.token, method),
        method = "POST",
        headers = {
            ["content-type"] = "application/json",
            ["content-length"] = #body,
        },
        source = ltn12.source.string(body),
        sink = socketutil.table_sink(chunks),
        create = secureSocket,
        redirect = false,
    }
    socketutil:reset_timeout()
    if not ok then
        return nil, describeNetworkError(status)
    end
    local reply = rapidjson.decode(table.concat(chunks))
    if type(reply) ~= "table" then
        return nil, string.format(_("unexpected server response (HTTP %s)"), tostring(status))
    end
    if not reply.ok then
        local code = reply.error_code or status
        return nil, describeApiError(code, reply.description), code
    end
    return reply.result
end

-- Downloads a file by file_path from getFile. Returns true, or nil, error text, response code.
function Api:download(file_path, target)
    local file, open_err = io.open(target, "wb")
    if not file then
        return nil, string.format(_("could not create the file: %s"), tostring(open_err))
    end

    local deadline = os.time() + self.DOWNLOAD_TIMEOUT
    local received, write_err = 0, nil
    local function sink(chunk)
        if not chunk then return 1 end
        if os.time() > deadline then return nil, "sink timeout" end
        local written, err = file:write(chunk)
        if not written then
            write_err = err
            return nil, err
        end
        received = received + #chunk
        return 1
    end

    local escaped_path = file_path:gsub("[^%w%-%._~/]", function(c)
        return string.format("%%%02X", c:byte())
    end)
    socketutil:set_timeout(self.BLOCK_TIMEOUT, self.DOWNLOAD_TIMEOUT)
    local ok, status, headers = http.request{
        url = string.format("%s/file/bot%s/%s", self.ROOT, self.token, escaped_path),
        sink = sink,
        create = secureSocket,
        redirect = false,
    }
    socketutil:reset_timeout()

    -- Running out of space may only show up when the buffer is flushed
    local flushed, flush_err = file:close()
    if write_err or not flushed then
        return nil, string.format(_("could not write the file: %s"), tostring(write_err or flush_err))
    elseif not ok then
        return nil, describeNetworkError(status)
    elseif status ~= 200 then
        return nil, string.format(_("the server did not return the file (HTTP %s)"), tostring(status)), status
    end
    local expected = tonumber(headers["content-length"])
    if expected and expected ~= received then
        return nil, _("the file was not downloaded completely")
    end
    return true
end

return Api
