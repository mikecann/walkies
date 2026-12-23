#!/bin/sh
# Walkies' newest App Store versions as JSON, for its Threadbear plugin. Poddle's script asks
# Apple, as they share a team and a key. On a computer without that checkout or the key there are
# none, and the panel doesn't show.
script="$HOME/dev/me/poddle/scripts/asc-status.mjs"
if [ ! -f "$script" ] || ! ls "$HOME"/.config/poddle/AuthKey_*.p8 >/dev/null 2>&1; then
  echo '{"versions":[]}'
  exit 0
fi
exec node "$script" 6826001880
