-- Run from the plugin directory: lua tests/test_i18n.lua
package.path = "./?.lua;" .. package.path

local FILES = { "_meta.lua", "main.lua", "teleporter_api.lua", "teleporter_sync.lua" }

local translations = require("teleporter_ru")

local function readFile(path)
    local file = assert(io.open(path, "r"))
    local text = file:read("*a")
    file:close()
    return text
end

local function placeholders(text)
    local found = {}
    for spec in text:gmatch("%%%a") do table.insert(found, spec) end
    return table.concat(found, " ")
end

local used = {}
for _, path in ipairs(FILES) do
    local source = readFile(path)
    assert(not source:find("[\208\209][\128-\191]"), path .. ": Cyrillic text outside teleporter_ru.lua")
    for literal in source:gmatch('%f[%w_]_%((%b"")%)') do
        used[assert(load("return " .. literal))()] = path
    end
end
assert(next(used), "no translatable texts found")
print("ok - no Cyrillic text in the code")

-- Inside "for _, x in" or "function(_, x)" a call to _() crashes, and luacheck doesn't notice
local UNDERSCORE = "%f[%w_]_%f[^%w_]"
local function redefinesUnderscore(line)
    local variables = line:match("%f[%w_]for%s+(.-)%s+in%s")
        or line:match("%f[%w_]function[^(]*(%b())")
        or line:match("%f[%w_]local%s+([^=]+)")
    return variables and variables:find(UNDERSCORE) and not line:find("teleporter_i18n", 1, true)
end
assert(redefinesUnderscore("for _, item in ipairs(items) do"))
assert(redefinesUnderscore("run(function(_, fd)"))
assert(redefinesUnderscore("local ok, _ = pcall(f)"))
assert(not redefinesUnderscore('for _i, item in ipairs(items) do print(_("Open")) end'))
for _, path in ipairs(FILES) do
    local number = 0
    for line in io.lines(path) do
        number = number + 1
        assert(not redefinesUnderscore(line), path .. ":" .. number .. ": _ is reserved for translations, use another name")
    end
end
print("ok - _ is not redefined")

for text, path in pairs(used) do
    assert(translations[text], path .. ": no Russian translation: " .. text)
    assert(placeholders(text) == placeholders(translations[text]), path .. ": placeholders differ: " .. text)
end
print("ok - every text is translated with the same placeholders")

for text in pairs(translations) do
    assert(used[text], "unused translation: " .. text)
end
print("ok - no unused translations")

local function lookup(lang)
    package.loaded["teleporter_i18n"] = nil
    package.loaded["gettext"] = setmetatable({ current_lang = lang }, {
        __call = function(_, text) return "gettext:" .. text end,
    })
    return require("teleporter_i18n")
end
assert(lookup("ru")("Check now") == translations["Check now"])
assert(lookup("ru")("unknown") == "gettext:unknown")
assert(lookup("C")("Check now") == "gettext:Check now")
assert(lookup("de")("Check now") == "gettext:Check now")
print("ok - Russian comes from the plugin, everything else from gettext")
