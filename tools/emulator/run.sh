#!/bin/sh
# Runs KOReader with the plugin in Docker: sh tools/emulator/run.sh
# Settings (including the bot token) and books are kept in tools/emulator/data.
set -eu

cd "$(dirname "$0")"
plugin=$(cd ../.. && pwd)
mkdir -p data

docker build -t teleporter-emulator .
echo "Open http://localhost:6080/vnc.html?autoconnect=1&resize=scale"
# The plugin is read-only: KOReader's plugin manager can delete plugin folders
docker run --rm --init --name teleporter-emulator --user "$(id -u):$(id -g)" \
    -p 127.0.0.1:6080:6080 \
    -v "$PWD/data:/data" \
    -v "$plugin:/data/plugins/teleporter.koplugin:ro" \
    teleporter-emulator
