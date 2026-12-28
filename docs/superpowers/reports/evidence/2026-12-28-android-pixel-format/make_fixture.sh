#!/bin/sh
# Two independent pulsed test tones. Switching the selected track changes the pitch.
set -eu
ffmpeg -v error -nostdin -n -f lavfi -i 'color=red:s=640x360:r=24:d=4' \
  -f lavfi -i 'color=blue:s=640x360:r=24:d=4' \
  -f lavfi -i 'color=lime:s=640x360:r=24:d=4' \
  -f lavfi -i 'color=white:s=640x360:r=24:d=4' \
  -f lavfi -i 'sine=frequency=425:sample_rate=48000:duration=16' \
  -f lavfi -i 'sine=frequency=1100:sample_rate=48000:duration=16' \
  -filter_complex "[0:v][1:v][2:v][3:v]concat=n=4:v=1:a=0[v];[4:a]volume='if(between(mod(t,4),1.2,3.7),1,0)':eval=frame[lo];[5:a]volume='if(between(mod(t,4),1.2,3.7),1,0)':eval=frame[hi]" \
  -map '[v]' -map '[lo]' -map '[hi]' -c:v libx264 -preset veryfast -crf 17 -g 24 -bf 0 -threads:v 1 -pix_fmt yuv420p \
  -c:a:0 aac -b:a:0 96k -c:a:1 libopus -b:a:1 96k -metadata:s:a:0 language=eng -metadata:s:a:1 language=fra \
  -disposition:a:0 default -disposition:a:1 0 -fflags +bitexact -flags:v +bitexact -flags:a +bitexact "$1"
