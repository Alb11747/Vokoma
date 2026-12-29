#!/usr/bin/env bash
# Usage: media.sh <folder>. Every picture shows its frame number in 20 cells:
# white, black, 17 bits (lowest first), odd parity.
set -euo pipefail
export out=$1 fps=30
mkdir -p "$out/parts"

part() { # name, first frame, seconds, bits per second, time stamp offset
  local first=$2 filter='' sum=1 bit value
  filter="drawbox=x=0:y=108:w=32:h=54:color=white:t=fill"
  filter+=",drawbox=x=32:y=108:w=608:h=54:color=black:t=fill"
  for bit in {0..16}; do
    value="mod(floor((n+$first)/$((1 << bit))),2)"
    filter+=",drawbox=x=$(((bit + 2) * 32)):y=108:w=32:h=54:color=white:t=fill:enable='$value'"
    sum+="+$value"
  done
  filter+=",drawbox=x=608:y=108:w=32:h=54:color=white:t=fill:enable='mod($sum,2)'"
  ffmpeg -hide_banner -loglevel error -nostdin \
    -f lavfi -i "color=c=0x203040:s=640x360:r=$fps" -f lavfi -i 'sine=frequency=440:sample_rate=48000' \
    -filter_complex "[0:v]$filter[v]" -map '[v]' -map 1:a -t "$3" \
    -c:v libx264 -preset ultrafast -threads 1 -pix_fmt yuv420p -g 60 -keyint_min 60 -sc_threshold 0 \
    -c:a aac -b:a 96k -output_ts_offset "$5" -f mpegts -muxrate "$4" "$1"
}
export -f part

# The rate changes every 30 s, and the time stamps start far from zero.
rates=(3000k 9000k 5000k 10000k 4000k 7000k 2500k 8000k 6000k 9500k)
{
  printf '%s\0' "part '$out/cbr-1500k.ts' 0 3600 1500k 0"
  printf '%s\0' "part '$out/cbr-7000k.ts' 0 600 7000k 0"
  for i in {0..19}; do
    printf '%s\0' "part '$out/parts/$(printf %02d "$i").ts' $((i * 30 * fps)) 30 ${rates[i % 10]} $((50000 + i * 30))"
  done
} | xargs -0 -P 4 -I{} bash -euo pipefail -c '{}'
cat "$out"/parts/*.ts > "$out/vbr.ts"
rm -r "$out/parts"

check() { # file, seconds
  local duration
  duration=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$out/$1")
  awk -v d="$duration" -v s="$2" 'BEGIN { exit !(d > s - 3 && d < s + 3) }' || { echo "$1: unexpected duration $duration" >&2; exit 1; }
  echo "$1: $(stat -c %s "$out/$1") bytes, $duration s"
}
check cbr-1500k.ts 3600
check cbr-7000k.ts 600
check vbr.ts 600
