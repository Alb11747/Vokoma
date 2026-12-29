#!/usr/bin/env bash
# Makes the test video: H.264 and AAC in MPEG-TS with a keyframe every 2 s, like
# a stream recording. A row of 16 cells shows the second, so a program can read
# the time from the screen: white, black, 12 bits (lowest first), odd parity,
# white. Marker.cs reads it.
set -euo pipefail
out=$1
seconds=3600
fps=30

filter=''
box() { # cell, colour, condition
  filter+=",drawbox=x=$(($1 * 40)):y=108:w=40:h=54:color=$2:t=fill${3:+:enable='$3'}"
}
sum=1
box 0 white
for cell in {1..14}; do box "$cell" black; done
box 15 white
for bit in {0..11}; do
  # Counting frames avoids rounding errors at the full second.
  value="mod(floor(n/$((fps << bit))),2)"
  box $((bit + 2)) white "$value"
  sum+="+$value"
done
box 14 white "mod($sum,2)"
filter+=",drawtext=fontfile=/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf:text='%{pts\\:hms}':fontsize=40:fontcolor=white:x=200:y=200"

# The constant rate fills the file with padding, so that a far seek needs data
# that the player cannot have yet.
ffmpeg -hide_banner -loglevel error -nostdin \
  -f lavfi -i "color=c=0x203040:s=640x360:r=$fps" -f lavfi -i 'sine=frequency=440:sample_rate=48000' \
  -filter_complex "[0:v]${filter#,}[v]" -map '[v]' -map 1:a -t "$seconds" \
  -c:v libx264 -preset ultrafast -pix_fmt yuv420p -g $((fps * 2)) -keyint_min $((fps * 2)) -sc_threshold 0 \
  -c:a aac -b:a 96k -f mpegts -muxrate 1500k "$out"

codecs=$(ffprobe -v error -show_entries stream=codec_name -of csv=p=0 "$out" | sort -u | xargs)
[[ $codecs == 'aac h264' ]] || { echo "Unexpected streams: $codecs" >&2; exit 1; }
duration=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$out")
awk -v d="$duration" -v s="$seconds" 'BEGIN { exit !(d > s - 3 && d < s + 3) }' ||
  { echo "Unexpected duration: $duration" >&2; exit 1; }
echo "Generated $(stat -c %s "$out") bytes, $duration s, $codecs"
