#!/bin/sh
# Prints how many times Dad's Pixel answers on the Wi-Fi with wireless debugging on, for the
# Threadbear plugin's "Update Dad's phone". Its serial is in a file on this Mac rather than here, as
# this repo is public: no file, no button. dns-sd never exits by itself, so it's stopped after 3
# seconds. The group's stderr is dropped so a "Terminated" note can't land in the count.
serial=$(cat "$HOME/.config/walkies/dads-pixel-serial" 2>/dev/null) || { echo 0; exit 0; }
{ dns-sd -B _adb-tls-connect._tcp local. & p=$!; sleep 3; kill $p; } 2>/dev/null | grep -c "adb-$serial" || true
