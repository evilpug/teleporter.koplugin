--[[
Translation lookup: local _ = require("teleporter_i18n")

KOReader's gettext doesn't know the plugin's texts, so the Russian ones come from teleporter_ru.lua.
Other languages get KOReader's own translation if it has the same text, otherwise English.
]]

local gettext = require("gettext")

local translations = {}
if gettext.current_lang:match("^ru") then
    translations = require("teleporter_ru")
end

return function(text)
    return translations[text] or gettext(text)
end
