# Contributing to TelePorter

There is nothing to build: the plugin is plain Lua that KOReader runs as is.

## Tests

You need Lua 5.1 or newer, or LuaJIT. The tests do not need KOReader, a network or a bot. Run them from the plugin folder:

```sh
lua tests/test_sync.lua  # message queue, senders, downloads
lua tests/test_main.lua  # notifications and recent books
lua tests/test_i18n.lua  # every text has a Russian translation
luacheck .               # static analysis, needs luacheck
```

GitHub Actions runs the same checks on every pull request. To run them before a commit or push, install [prek](https://github.com/j178/prek) and luacheck, then enable the hooks once:

```sh
prek install
```

The hooks also refuse to commit a Telegram bot token.

## Emulator

To try the plugin without a device, run KOReader in Docker and open the address it prints:

```sh
sh tools/emulator/run.sh
```

- Restart KOReader to see changes in the code.
- Use a separate test bot: with the same token, the emulator takes books away from your e-reader.
- Enter the token through the menu: `token.txt` does not work here, because the plugin folder is read-only.
- Settings, the token and books are kept in `tools/emulator/data`, which git ignores. Delete this folder to start from scratch.
- To stop it, run `docker stop teleporter-emulator`.

Sleep, Wi-Fi and the Kindle library still have to be checked on a real device.

## Interface texts

Texts are written in English inside `_()`, so do not use `_` as a variable name. Add the Russian translation of every new text to `teleporter_ru.lua`, otherwise the tests fail.
