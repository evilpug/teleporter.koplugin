#!/bin/sh
# Runs inside the container
Xvnc :0 -geometry "${EMULATE_READER_W}x${EMULATE_READER_H}" -depth 24 -localhost -SecurityTypes None &
websockify --web /usr/share/novnc 6080 localhost:5900 &

until [ -S /tmp/.X11-unix/X0 ]; do sleep 0.1; done

# Started without bin/koreader, KOReader emulates an e-ink device with sleep and a Wi-Fi switch
cd /opt/koreader || exit
code=85
while [ "$code" -eq 85 ]; do # 85 means "Restart KOReader"
    ./reader.lua
    code=$?
done
