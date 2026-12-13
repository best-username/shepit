#!/bin/bash
# Render the social preview: ./render.sh [variant a|b|c] [output png]
# Default: the chosen variant to docs/assets/social-preview.png. Needs Google Chrome.
set -euo pipefail
cd "$(dirname "$0")"
v=${1:-a}
out=${2:-../social-preview.png}
chrome="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
"$chrome" --headless=new --disable-gpu --hide-scrollbars --force-device-scale-factor=1 \
  --window-size=1280,640 --screenshot="$out" "file://$PWD/index.html?v=$v" 2>/dev/null
sips -g pixelWidth -g pixelHeight "$out" | tail -2
ls -l "$out" | awk '{print "bytes:", $5}'
