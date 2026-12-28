-- AppStore reads this file before the plugin's own modules can be found.
local ok, _ = pcall(require, "teleporter_i18n")
if not ok then _ = require("gettext") end

return {
    fullname = "TelePorter",
    description = _("Downloads files sent to your Telegram bot into a folder on the device."),
    version = "1.0.0",
}
