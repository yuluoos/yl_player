#!/bin/sh
# Generate owned SDR AV1/Opus fixtures with a one-second RGBW marker and 997 Hz tone.
set -eu
out=${1:?Specify a fixture directory}
mkdir -p "$out"
for variant in 1280x720 1920x1080 1920x1080-25 1280x720-25 1280x720-30 1280x720-23976 1280x720-2997 1920x1080-30 1920x1080-2997 1920x1080-23976; do
  size=${variant%-*}
  rate=24
  if [ "$variant" != "$size" ]; then rate=${variant##*-}; fi
  if [ "$rate" = 2997 ]; then rate=30000/1001; fi
  if [ "$rate" = 23976 ]; then rate=24000/1001; fi
  ffmpeg -v error -nostdin -n \
    -f lavfi -i "testsrc2=size=${size}:rate=${rate}:duration=12" \
    -f lavfi -i "sine=frequency=997:sample_rate=48000:duration=12" \
    -vf "drawbox=iw/3:ih/3:iw/3:ih/3:red:t=fill,drawbox=iw/3:ih/3:iw/3:ih/3:lime:t=fill:enable='between(mod(t,4),1,2)',drawbox=iw/3:ih/3:iw/3:ih/3:blue:t=fill:enable='between(mod(t,4),2,3)',drawbox=iw/3:ih/3:iw/3:ih/3:white:t=fill:enable='gte(mod(t,4),3)',setparams=range=limited:color_primaries=bt709:color_trc=bt709:colorspace=bt709" \
    -c:v libsvtav1 -svtav1-params color-primaries=1:transfer-characteristics=1:matrix-coefficients=1 -preset 10 -crf 36 -g 24 -pix_fmt yuv420p -colorspace bt709 -color_trc bt709 -color_primaries bt709 \
    -c:a libopus -b:a 64k -fflags +bitexact -flags:v +bitexact -flags:a +bitexact "$out/av1-$variant.mkv"
done

# Keep all twelve seconds of video, but stop reading audio after five.
source="$out/av1-1280x720-30.mkv"
ffmpeg -v error -nostdin -n -i "$source" -t 5 -i "$source" \
  -map 0:v:0 -map 1:a:0 -c copy -fflags +bitexact "$out/av1-1280x720-tail.mkv"

# A file without an audio stream has no AudioTrack clock at any point.
ffmpeg -v error -nostdin -n -i "$source" -map 0:v:0 -c copy -fflags +bitexact \
  "$out/av1-1280x720-silent.mkv"

# No padding packets. The first audio timestamp is six seconds into the video.
ffmpeg -v error -nostdin -n -i "$source" -itsoffset 6 -i "$source" -t 12 \
  -map 0:v:0 -map 1:a:0 -c copy -fflags +bitexact "$out/av1-1280x720-delay.mkv"

# Drop Opus packets only. Preserve video and the timestamps on both sides
# of the gap, including a shorter gap within one AudioTrack queue.
for variant in gap shortgap; do
  end=7
  if [ "$variant" = shortgap ]; then end=4.4; fi
  ffmpeg -v error -nostdin -n -i "$source" -c copy \
    -bsf:a "noise=drop='between(pts*tb,4,$end)'" -fflags +bitexact \
    "$out/av1-1280x720-$variant.mkv"
done
