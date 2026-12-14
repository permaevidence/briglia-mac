#!/bin/zsh
# Regenerate the light and dark main-window assets from the 24 fps originals.
set -euo pipefail
[[ $# == 1 || ( $# == 2 && $2 == --dark-only ) ]] || { print -u2 "usage: $0 <source-dir> [--dark-only]"; exit 64; }
src=${1:A}
script_dir=${0:A:h}
encode_dark() { /opt/homebrew/bin/python3 -I "$script_dir/matte_bree_dark.py" "$src"; }
if [[ $# == 2 ]]; then
  encode_dark
  exit 0
fi
out=${0:A:h:h}/App/Resources
filter='crop=1008:1008:72:72,scale=288:288:flags=lanczos'
ffmpeg=/opt/homebrew/bin/ffmpeg
ffprobe=/opt/homebrew/bin/ffprobe

encode() {
  local file="$out/bree-$2.mp4"
  "$ffmpeg" -nostdin -loglevel error -y -i "$src/$1.mp4" -map_metadata -1 -an -vf "$filter" \
    -c:v libx264 -preset veryslow -crf 20 -pix_fmt yuv420p -g 24 -movflags +faststart "$file"
  local info
  info=$("$ffprobe" -v error -select_streams v:0 -count_frames -show_entries stream=avg_frame_rate,nb_read_frames \
    -of csv=p=0 "$file")
  print "${file:t}  $(stat -f %z "$file") bytes  fps,frames=$info"
  [[ "$info" == "24/1,$3" ]]
}
encode 01-Start start 96
encode 02-Typing-Loop-v3 typing 88
encode 03-Return return 96
"$ffmpeg" -nostdin -loglevel error -y -i "$src/01-Start.mp4" -map_metadata -1 -an -vf "$filter" \
  -frames:v 1 -update 1 "$out/bree-still.png"
print "bree-still.png  $(stat -f %z "$out/bree-still.png") bytes"
encode_dark
